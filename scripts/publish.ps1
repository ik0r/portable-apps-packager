<#
.SYNOPSIS
  Build, publish and write back the apps chosen by detect.ps1 — in one job.

.DESCRIPTION
  This is the whole "state" story. There is no second runner, no manifest
  download and no reconciliation: the same machine that builds the .paf.exe
  publishes its Release, updates config.json / README / the committed manifest
  and pushes one commit. Release tags are <AppId>-<Version>.

  Each app is isolated: a failed build does not stop the others, and only apps
  that actually produced a verified package are published or marked installed.

  Pushes made with GITHUB_TOKEN do not re-trigger the workflow, so the write-back
  commit cannot start a build loop.

.PARAMETER Plan
  JSON array of {app,id,version,tag} from detect.ps1.

.PARAMETER DryRun
  Report the plan without building, publishing or committing.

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
    Write-Log 'Publish plan is empty; nothing to do.'
    exit 0
}

$published = @()
$failed = @()

foreach ($entry in $entries) {
    $app = [string]$entry.app
    $expectedId = [string]$entry.id
    $expectedVersion = [string]$entry.version
    Write-Log "===== $app ($expectedVersion) ====="

    if ($DryRun) {
        Write-Log "[DryRun] would build and publish $expectedId $expectedVersion"
        $published += $app
        continue
    }

    # build.ps1 is a child *script* (not a process): its `exit` returns to us
    # with $LASTEXITCODE, so one broken app can be skipped without losing the
    # rest of the plan.
    $global:LASTEXITCODE = 0
    & (Join-Path $PSScriptRoot 'build.ps1') -App $app -Force -Verify -CleanStage
    $buildCode = $LASTEXITCODE
    if ($null -eq $buildCode) { $buildCode = 0 }
    if ($buildCode -ne 0) {
        Write-Log "$app`: build failed (exit $buildCode); not publishing" 'ERROR'
        $failed += $app
        continue
    }

    $pkg = Join-Path $tools.OutputDir ("{0}_{1}.paf.exe" -f $expectedId, $expectedVersion)
    $mfPath = "$pkg.manifest.json"
    if (-not (Test-Path -LiteralPath $pkg)) {
        Write-Log "$app`: expected package missing ($pkg); not publishing" 'ERROR'
        $failed += $app
        continue
    }
    if (-not (Test-Path -LiteralPath $mfPath)) {
        Write-Log "$app`: build manifest missing ($mfPath); not publishing" 'ERROR'
        $failed += $app
        continue
    }
    try {
        $mf = Get-Content -LiteralPath $mfPath -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch {
        Write-Log "$app`: unreadable build manifest - $_" 'ERROR'
        $failed += $app
        continue
    }

    # Use the manifest as the authority for the published identity: it is the
    # exact bytes we just built and verified, even if the upstream probe raced.
    $id = [string]$mf.appId
    $version = [string]$mf.version
    $tag = '{0}-{1}' -f (ConvertTo-TagToken $id), (ConvertTo-TagToken $version)
    $hash = (Get-FileHash -LiteralPath $pkg -Algorithm SHA256).Hash.ToLowerInvariant()
    if ([string]$mf.packageSha256 -ne $hash) {
        Write-Log "$app`: manifest hash does not match the package; not publishing" 'ERROR'
        $failed += $app
        continue
    }

    # Delete the old Release only after the replacement exists and passed
    # -Verify; --cleanup-tag lets `gh release create` start from a clean ref.
    $view = Invoke-GhNative -Arguments @('release', 'view', $tag)
    if ($view -eq 0) {
        $del = Invoke-GhNative -Arguments @('release', 'delete', $tag, '--yes', '--cleanup-tag') -ShowOutput
        if ($del -ne 0) {
            Write-Log "$app`: could not delete old Release $tag (exit $del)" 'ERROR'
            $failed += $app
            continue
        }
    }
    $notes = "App: $id`nVersion: $version`nTag: $tag`nSource commit: $env:GITHUB_SHA`nSHA256: $hash"
    $ghArgs = @('release', 'create', $tag, $pkg, $mfPath) + @(
        '--title', "$id $version", '--notes', $notes
    )
    $created = Invoke-GhNative -Arguments $ghArgs -ShowOutput
    if ($created -ne 0) {
        Write-Log "$app`: gh release create failed for $tag (exit $created)" 'ERROR'
        $failed += $app
        continue
    }
    Write-Log "Published $tag" 'OK'

    # Same-job write-back: no manifest download, no cache re-materialization.
    $cfgPath = Join-Path $tools.AppsDir "$app\config.json"
    if ((Read-AppConfig -AppDir (Join-Path $tools.AppsDir $app)).InstalledVersion -ne $version) {
        Set-ConfigJsonProperty -Path $cfgPath -Property 'installed' -Value $version
        Write-Log "$id`: installed -> $version" 'OK'
    }
    $published += $app
}

if ($published.Count -eq 0) {
    Write-Log 'No app was published; nothing to commit.'
    if ($failed.Count -gt 0) { exit 1 }
    exit 0
}

if ($DryRun) {
    Write-Log "[DryRun] would refresh README and commit state for: $($published -join ', ')"
    exit 0
}

# README's SHA column comes from the manifests produced above. Releases hold
# the .paf.exe bytes; output\*.paf.exe stays gitignored.
$check = Join-Path $PSScriptRoot 'check.ps1'
$ids = @()
foreach ($app in $published) {
    try { $ids += [string](Read-AppConfig -AppDir (Join-Path $tools.AppsDir $app)).Id } catch { }
}
$checkArgs = @('-RefreshHashes', '-FromManifests')
if ($ids.Count -gt 0) { $checkArgs += @('-Apps', ($ids -join ',')) }
$global:LASTEXITCODE = 0
& $check @checkArgs
$checkCode = $LASTEXITCODE
if ($null -eq $checkCode) { $checkCode = 0 }
if ($checkCode -ne 0) { throw "check.ps1 -RefreshHashes failed (exit $checkCode)" }

Push-Location $root
try {
    # config/README/manifests plus only the files\ trees of apps we rebuilt:
    # those trees contain the version-keyed archiveCache ZIPs that build.ps1
    # replaced on this very runner. Unrelated apps' fixed sources are untouched.
    $stageArgs = @('add', '-A', '--', 'apps/*/config.json', 'README.md', 'output/*.manifest.json')
    foreach ($app in $published) {
        # Most apps have no files\ directory; passing a non-existent pathspec
        # makes `git add` fail and would abort the whole write-back.
        $filesDir = Join-Path $tools.AppsDir "$app\files"
        if (Test-Path -LiteralPath $filesDir -PathType Container) { $stageArgs += "apps/$app/files/" }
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
        git commit -m "ci: publish $(@($published).Count) app(s) and refresh status"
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
    Write-Log "$($failed.Count) app(s) failed: $($failed -join ', ')" 'ERROR'
    exit 1
}
exit 0
