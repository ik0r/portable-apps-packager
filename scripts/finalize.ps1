<#
.SYNOPSIS
  Write back state for apps published by the matrix build, in ONE job.

.DESCRIPTION
  Runs after the build matrix. For each app in the plan whose Release exists,
  it downloads that Release's manifest (a few KB) — the authoritative record
  of what build produced — and:

    * sets config.json version.installed from manifest.version
    * refreshes the README status table from manifest.packageSha256
    * for git-tracked versioned archiveCache apps (detected from config.json),
      downloads the exact ZIP from manifest.upstreamUrl/upstreamSha256 into the
      config's files/<versioned path> and removes stale sibling versions

  It then commits config.json / README / manifests / restored caches once and
  pushes. No version probing, no hash recomputation, no fingerprint, no plan
  arbitration: every value comes from the manifest build already published.

  Only apps whose Release exists and whose manifest version matches the plan
  are written back — a failed matrix leg simply leaves that app untouched.
  GITHUB_TOKEN pushes do not re-trigger the workflow.

.PARAMETER Plan
  JSON array of {app,id,version,tag} from detect.ps1.

.PARAMETER DryRun
  Report what would be written back without downloading or committing.

.PARAMETER NoPush
  Commit locally but do not push (useful for inspecting the commit).
#>
param(
    [string]$Plan = '[]',
    [switch]$DryRun,
    [switch]$NoPush
)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Set-Location $root
. (Join-Path $PSScriptRoot 'common.ps1')
. (Join-Path $PSScriptRoot 'gh-helpers.ps1')

$tools = Get-ToolPaths
$entries = @(ConvertFrom-JsonArray -Json $Plan)
if ($entries.Count -eq 0) {
    Write-Log 'Finalize plan is empty; nothing to do.'
    exit 0
}

$written = @()
$failed = @()
$cacheRestored = @()   # apps whose files\ actually changed (tracked cache only)

foreach ($entry in $entries) {
    $app = [string]$entry.app
    $expectedId = [string]$entry.id
    $expectedVersion = [string]$entry.version
    $tag = [string]$entry.tag
    if (-not $tag) {
        $tag = '{0}-{1}' -f (ConvertTo-TagToken $expectedId), (ConvertTo-TagToken $expectedVersion)
    }
    Write-Log "===== $app ($tag) ====="

    # A Release that never got published means this leg failed; skip it and let
    # the next scheduled run retry. Never fall back to a stale manifest in
    # output\ — only the manifest just published for this tag is authoritative.
    $view = Invoke-GhNative -Arguments @('release', 'view', $tag)
    if ($view -ne 0) {
        Write-Log "$app`: Release $tag not found; skipping write-back" 'WARN'
        $failed += $app
        continue
    }

    # Download the manifest for THIS tag into a private temp dir so a stale
    # output\*.manifest.json from the checkout cannot be mistaken for it.
    $tmpDir = Join-Path $tools.StagingDir "finalize-$tag"
    if (Test-Path -LiteralPath $tmpDir) { Remove-Item -LiteralPath $tmpDir -Recurse -Force }
    New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null
    $dl = Invoke-GhNative -Arguments @('release', 'download', $tag, '--pattern', '*.manifest.json', '--dir', $tmpDir, '--clobber') -ShowOutput
    if ($dl -ne 0) {
        Write-Log "$app`: could not download manifest for $tag (exit $dl); skipping" 'WARN'
        $failed += $app
        continue
    }
    $manifests = @(Get-ChildItem -LiteralPath $tmpDir -Filter '*.manifest.json' -File)
    if ($manifests.Count -eq 0) {
        Write-Log "$app`: no manifest asset in $tag; skipping" 'WARN'
        $failed += $app
        continue
    }
    $mfPath = $manifests[0].FullName
    try {
        $mf = Get-Content -LiteralPath $mfPath -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch {
        Write-Log "$app`: unreadable manifest - $_; skipping" 'WARN'
        $failed += $app
        continue
    }

    # Manifest is authority. Guard against a mismatched/old Release asset.
    $id = [string]$mf.appId
    $version = [string]$mf.version
    if ($id -ne $expectedId -or $version -ne $expectedVersion) {
        Write-Log "$app`: manifest $id $version != plan $expectedId $expectedVersion; skipping" 'WARN'
        $failed += $app
        continue
    }
    # A git-tracked versioned archiveCache is an authored property of config
    # (bytes.source=archiveCache + files\xxx-{version}.zip), visible in every
    # checkout. No manifest field needed to announce it: ask the config.
    $appDir = Join-Path $tools.AppsDir $app
    $cfg = Read-AppConfig -AppDir $appDir
    $cache = $null
    if ($cfg.ArchiveCachePath) {
        $candidate = Get-AppArchiveCachePath -Config $cfg -AppDir $appDir -Tools $tools -Version $version
        if ($candidate.Tracked -and $candidate.Versioned) { $cache = $candidate }
    }

    if ($DryRun) {
        $cacheHint = if ($cache) { [string]$cache.Path } else { 'none' }
        Write-Log "[DryRun] would write back $id -> $version (cache: $cacheHint)"
        $written += $app
        continue
    }

    # 1) config.json installed <- manifest.version
    $cfgPath = Join-Path $appDir 'config.json'
    if ($cfg.InstalledVersion -ne $version) {
        Set-ConfigJsonProperty -Path $cfgPath -Property 'installed' -Value $version
        Write-Log "$id`: installed -> $version" 'OK'
    }

    # 2) copy the authoritative manifest into output\ so check.ps1 can refresh
    #    the README SHA column from it (never recomputing a .paf.exe hash).
    $destMf = Join-Path $tools.OutputDir "$($manifests[0].Name)"
    Copy-Item -LiteralPath $mfPath -Destination $destMf -Force

    # Version upgrades write a NEW versioned filename, so the old manifest would
    # linger forever in git (git add -A stages adds, never removals). build.ps1
    # prunes on its own ephemeral runner; here in finalize we must prune the
    # checkout that actually gets committed. Reuse the same tested helper.
    $pruned = Remove-StaleVersionArtifacts -OutputDir $tools.OutputDir -AppId $id -KeepVersion $version
    if ($pruned -and $pruned.Count -gt 0) {
        Write-Log "$id`: pruned stale artifacts: $($pruned -join ', ')" 'OK'
    }

    # 3) git-tracked versioned archiveCache: re-materialize the exact bytes the
    #    build used, from the manifest's own URL/anchor. Hash match = no network.
    if ($cache) {
        $url = if ($mf.PSObject.Properties['upstreamUrl']) { [string]$mf.upstreamUrl } else { '' }
        $sha = if ($mf.PSObject.Properties['upstreamSha256']) { [string]$mf.upstreamSha256 } else { '' }
        if (-not $url -or $sha -notmatch '^[0-9a-fA-F]{64}$') {
            Write-Log "$id`: tracked cache but manifest lacks upstreamUrl/upstreamSha256; skipping cache" 'WARN'
        } else {
            $dest = $cache.Path
            try {
                Invoke-Download -Url $url -Destination $dest -Sha256 $sha -Sidecar -ShaSource 'manifest-sidecar' | Out-Null
                Remove-StaleVersionCaches -Cache $cache -KeepPath $dest
                $cacheRestored += $app
                Write-Log "$id`: cache ready at $dest" 'OK'
            } catch {
                # Upstream drift must not block the rest of the write-back: the
                # config/README/manifest state is still consistent. Leave the
                # existing cache untouched; the next real build re-probes.
                Write-Log "$id`: cache re-materialization failed - $_" 'WARN'
            }
        }
    }

    $written += $app
}

if ($written.Count -eq 0) {
    Write-Log 'No app was written back; nothing to commit.'
    if ($failed.Count -gt 0) { exit 1 }
    exit 0
}

if ($DryRun) {
    Write-Log "[DryRun] would refresh README and commit state for: $($written -join ', ')"
    exit 0
}

# README's SHA column comes from the manifests just downloaded from Releases.
$check = Join-Path $PSScriptRoot 'check.ps1'
$ids = @()
foreach ($app in $written) {
    try { $ids += [string](Read-AppConfig -AppDir (Join-Path $tools.AppsDir $app)).Id } catch { }
}
# Named parameters, NOT array splatting: on Windows PowerShell 5.1,
# `& $check @checkArgs` with a string script path binds positionally, so
# '-RefreshHashes' landed in $App and check.ps1 tried apps/-RefreshHashes.
$appsCsv = if ($ids.Count -gt 0) { $ids -join ',' } else { '' }
$global:LASTEXITCODE = 0
& $check -RefreshHashes -FromManifests -Apps $appsCsv
$checkCode = $LASTEXITCODE
if ($null -eq $checkCode) { $checkCode = 0 }
if ($checkCode -ne 0) { throw "check.ps1 -RefreshHashes failed (exit $checkCode)" }

Push-Location $root
try {
    $stageArgs = @('add', '-A', '--', 'apps/*/config.json', 'README.md', 'output/*.manifest.json')
    # Only apps whose cache was actually restored: never stage another app's
    # hand-maintained files\ sources, and never stage a non-existent pathspec.
    foreach ($app in ($cacheRestored | Select-Object -Unique)) {
        $stageArgs += "apps/$app/files/"
    }
    git @stageArgs
    if ($LASTEXITCODE -ne 0) { throw "git add failed (exit $LASTEXITCODE)" }

    git diff --cached --quiet
    if ($LASTEXITCODE -eq 0) {
        Write-Log 'No tracked state changes to commit; skipping.'
    } else {
        $staged = @(git diff --cached --name-only)
        Write-Log "Staged $($staged.Count) file(s): $($staged -join ', ')"
        git config user.name  'github-actions[bot]'
        git config user.email '41898282+github-actions[bot]@users.noreply.github.com'
        git commit -m "ci: write back $(@($written).Count) app(s) after publish"
        if ($LASTEXITCODE -ne 0) { throw "git commit failed (exit $LASTEXITCODE)" }
        if ($NoPush) {
            Write-Log 'NoPush: commit created locally, not pushed.'
        } else {
            git push origin HEAD:main
            if ($LASTEXITCODE -ne 0) { throw "git push failed (exit $LASTEXITCODE)" }
            Write-Log 'Pushed state to origin/main.' 'OK'
        }
    }
} finally {
    Pop-Location
}

if ($failed.Count -gt 0) {
    Write-Log "$($failed.Count) app(s) skipped (no Release / mismatch): $($failed -join ', ')" 'WARN'
}
exit 0
