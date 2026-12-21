<#
.SYNOPSIS
  After the per-app CI build/Release jobs, sync repo state back to main.
.DESCRIPTION
  Two modes:

  * -FromManifests (CI): the sync runner downloaded each app's small
    .manifest.json straight from its Release (no Actions artifacts, no
    .paf.exe). Versions, package filenames and SHA256 all come from those
    manifests, so README, config.json and the committed manifests describe the
    exact bytes published in the Release. Stale older manifests are pruned
    HERE (the build runner's cleanup never reaches this fresh checkout).

  * legacy (local dry-run): reads logs\check-latest.json produced by check.ps1.

  In both cases -Apps restricts the operation to the apps that were actually
  built or needed a sync-only repair; failed/skipped apps are never marked as
  installed.

  Writes version.installed in each affected config.json, refreshes the README
  status table offline, and commits ONLY tracked state files:
  apps\*\config.json, the exact version-keyed archive caches restored from the
  downloaded Release manifests, README.md and output\*.manifest.json. Other
  apps\*\files\* inputs (hand-maintained fixed sources) are never swept in.
  .paf.exe stays gitignored (Releases are the distribution channel).

  Manifest comparison strips buildTime/verifiedAt only. packageSha256 is kept:
  README's SHA column is derived from the same manifest, so dropping the hash
  would leave README, the committed manifest and the Release asset disagreeing.

  Pushes made with GITHUB_TOKEN do not re-trigger workflows, so no build loop.
.PARAMETER Apps
  Comma-separated config Ids that need syncing (detect.ps1 outputs `allids`).
  App directory names are also accepted. Empty means "everything in the
  report/manifest dir" (legacy local behaviour).
.PARAMETER FromManifests
  Read versions/hashes from output\*.paf.exe.manifest.json instead of
  logs\check-latest.json, and prune stale manifests per app.
.PARAMETER Plan
  JSON array of {id,version,file} describing the manifests actually downloaded
  from Releases this run. When present it is authoritative (handles version
  rollbacks) and also drives re-materialization of git-tracked version-keyed
  archive caches.
.PARAMETER DryRun
  Do not modify files or git; report what would be synced/committed.
.PARAMETER NoPush
  Commit locally but do not push (useful for verifying the commit contents).
#>
param(
    [string]$Apps = '',
    [switch]$FromManifests,
    [string]$Plan = '',
    [switch]$DryRun,
    [switch]$NoPush
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

# Strip only wall-clock fields. packageSha256 is deliberately NOT volatile:
# the README row is generated from that exact value, so a manifest whose hash
# changed must be committed together with the README.
function Get-StableManifestText {
    param([string]$Json)
    try {
        $obj = ConvertFrom-Json -InputObject $Json
        foreach ($name in @('buildTime', 'verifiedAt')) {
            $obj.PSObject.Properties.Remove($name)
        }
        return ($obj | ConvertTo-Json -Depth 8 -Compress)
    } catch {
        return $null
    }
}

$tools = Get-ToolPaths

# Resolve the -Apps selection to config Ids. detect.ps1 emits Ids, but accept
# directory names too so `-Apps pixpin` works locally.
$targetKeys = @()
if ($Apps) {
    foreach ($token in ($Apps -split ',')) {
        $k = $token.Trim().ToLowerInvariant()
        if ($k) { $targetKeys += $k }
    }
}
$cfgByDir = @{}
foreach ($d in (Get-ChildItem -LiteralPath $tools.AppsDir -Directory)) {
    $cfgPath = Join-Path $d.FullName 'config.json'
    if (-not (Test-Path -LiteralPath $cfgPath)) { continue }
    try { $cfgByDir[$d.Name] = Read-AppConfig -AppDir $d.FullName } catch { }
}
$allowedIds = @()
if ($targetKeys.Count -gt 0) {
    foreach ($kv in $cfgByDir.GetEnumerator()) {
        $id = [string]$kv.Value.Id
        if ($targetKeys -contains $kv.Key.ToLowerInvariant() -or $targetKeys -contains $id.ToLowerInvariant()) {
            $allowedIds += $id
        }
    }
    $allowedIds += $targetKeys
}
$wanted = [scriptblock]{
    param([string]$Id)
    if ($allowedIds.Count -eq 0) { return $true }
    return @($allowedIds | Where-Object { ([string]$_).ToLowerInvariant() -eq $Id.ToLowerInvariant() }).Count -gt 0
}

# appId -> version from the authoritative source for this run.
$latestById = @{}
$planById = @{}
if ($FromManifests) {
    if ($Plan) {
        # The workflow knows exactly which Release manifests it downloaded.
        # Prefer that list over "highest version in output\": an upstream
        # rollback or a forced old-version rebuild must win over the newer
        # manifest left in the checkout.
        foreach ($r in (ConvertFrom-JsonArray -Json $Plan)) {
            $id = [string]$r.id
            $version = [string]$r.version
            $file = [string]$r.file
            if (-not $id -or -not $version -or -not $file -or -not (& $wanted $id)) { continue }
            $full = Join-Path $tools.OutputDir $file
            if (-not (Test-Path -LiteralPath $full)) { throw "Planned manifest missing: $full" }
            try {
                $mf = Get-Content -LiteralPath $full -Raw -Encoding UTF8 | ConvertFrom-Json
            } catch { throw "Unreadable planned manifest: $full" }
            if ([string]$mf.appId -ne $id -or [string]$mf.version -ne $version) {
                throw "Planned manifest $file does not describe $id $version"
            }
            $planById[$id] = [pscustomobject]@{ Version = $version; File = $file; Manifest = $mf }
            $latestById[$id] = $version
        }
    } else {
        # Legacy local mode: a checkout already contains the previously
        # committed manifest and a version upgrade leaves a second one in
        # output\. Pick the newest per appId instead of throwing, exactly like
        # check.ps1's README merge.
        $manifests = Get-LatestManifestByApp -Path $tools.OutputDir -AllowedIds $allowedIds
        if ($manifests.Count -eq 0) { throw "No usable manifests in $($tools.OutputDir); nothing to sync" }
        foreach ($kv in $manifests.GetEnumerator()) {
            $latestById[$kv.Key] = [string]$kv.Value.Version
        }
    }
} else {
    $reportPath = Join-Path $tools.LogsDir 'check-latest.json'
    if (-not (Test-Path -LiteralPath $reportPath)) {
        throw "Version report not found: $reportPath (run check.ps1 in the detect step first)"
    }
    $parsed = ConvertFrom-Json -InputObject (Get-Content -LiteralPath $reportPath -Raw -Encoding UTF8)
    $rows = @($parsed)
    foreach ($r in $rows) {
        $id = [string]$r.App
        if (-not (& $wanted $id)) { continue }
        if ($r.Latest -eq 'ERR' -or $r.Latest -eq '?' -or -not $r.Latest) {
            throw "Refusing to sync unresolved version for: $id"
        }
        if ($latestById.ContainsKey($id)) { throw "Duplicate app id in version report: $id" }
        $latestById[$id] = [string]$r.Latest
    }
}
if ($latestById.Count -eq 0) { throw 'No app versions available to sync' }

$synced = @()
$restoredPaths = @()
foreach ($appDir in (Get-ChildItem -LiteralPath $tools.AppsDir -Directory)) {
    if ($appDir.Name -eq '_template') { continue }
    if (-not $cfgByDir.ContainsKey($appDir.Name)) { continue }
    $cfg = $cfgByDir[$appDir.Name]
    if (-not $cfg.Id -or -not $latestById.ContainsKey([string]$cfg.Id)) { continue }
    $id = [string]$cfg.Id
    $latest = $latestById[$id]
    if ($cfg.InstalledVersion -ne $latest) {
        if ($DryRun) {
            Write-Log "[DryRun] $id`: installed $($cfg.InstalledVersion) -> $latest"
        } else {
            # All 3D configs store the version at version.installed.
            Set-ConfigJsonProperty -Path (Join-Path $appDir.FullName 'config.json') -Property 'installed' -Value $latest
            Write-Log "Synced $id`: installed -> $latest" 'OK'
        }
        $synced += "$id=$latest"
    }
    # A resource-only rebuild keeps the same version but still needs its
    # manifest/README refreshed, so track all affected apps, not only bumps.
    if (-not $DryRun -and $FromManifests) {
        if ($planById.ContainsKey($id)) {
            $entry = $planById[$id]
            $removed = Remove-OtherManifests -OutputDir $tools.OutputDir -AppId $id -KeepFileName $entry.File
            if ($removed -and $removed.Count -gt 0) {
                Write-Log "Removed manifests not downloaded this run for $id`: $($removed -join ', ')"
            }
            # build.ps1 changed tracked version-keyed caches on its own runner;
            # bring them back from the same upstream bytes recorded in the
            # Release manifest so main does not keep a stale ZIP forever.
            $restored = Restore-TrackedArchiveCache -Config $cfg -Version $latest -Manifest $entry.Manifest -Tools $tools
            if ($restored -and $restored.Count -gt 0) {
                $restoredPaths += $restored
                Write-Log "Restored tracked cache for $id`: $($restored -join ', ')"
            }
        } else {
            $pruned = Remove-StaleVersionArtifacts -OutputDir $tools.OutputDir -AppId $id -KeepVersion $latest
            if ($pruned -and $pruned.Count -gt 0) {
                Write-Log "Pruned stale artifacts of $id`: $($pruned -join ', ')"
            }
        }
    }
}

if (-not $DryRun) {
    # Offline refresh. In CI mode the manifest is the source of truth for the
    # README SHA column (no .paf.exe on this runner).
    $checkArgs = @('-RefreshHashes')
    if ($FromManifests) { $checkArgs += '-FromManifests' }
    if ($targetKeys.Count -gt 0) { $checkArgs += @('-Apps', ($allowedIds -join ',')) }
    & (Join-Path $PSScriptRoot 'check.ps1') @checkArgs
    if ($LASTEXITCODE -ne 0) { throw "check.ps1 -RefreshHashes failed (exit $LASTEXITCODE)" }
}

Write-Log "Version sync: $($latestById.Count) app(s) in scope, $($synced.Count) version bump(s); DryRun=$DryRun"

if ($DryRun) { exit 0 }

# Stage only tracked state. Quoted pathspecs are expanded by git, not PowerShell.
# Cache files are added by exact repo-relative path from the restore step: a
# blanket 'apps/*/files/*' would also stage unrelated fixed source inputs.
Push-Location $tools.Root
try {
    $stageArgs = @('-A', '--', 'apps/*/config.json', 'README.md', 'output/*.manifest.json') + $restoredPaths
    git add @stageArgs
    if ($LASTEXITCODE -ne 0) { throw "git add failed (exit $LASTEXITCODE)" }

    # A rebuild can regenerate a manifest with a new buildTime/verifiedAt only.
    # Unstage those no-op changes; new files, deletions and genuine changes
    # (version, hashes, source, toolchain, buildInputs) stay staged.
    $stagedManifests = @(git diff --cached --name-only -- 'output/*.manifest.json')
    foreach ($rel in $stagedManifests) {
        $workPath = Join-Path $tools.Root $rel
        if (-not (Test-Path -LiteralPath $workPath)) { continue }  # deletion: keep
        $inHead = @(git ls-tree -r --name-only HEAD -- $rel)
        if ($inHead.Count -eq 0) { continue }                      # new file: keep
        $headText = (git show "HEAD:$rel") -join "`n"
        $workText = Get-Content -LiteralPath $workPath -Raw -Encoding UTF8
        $headStable = Get-StableManifestText $headText
        $workStable = Get-StableManifestText $workText
        if ($headStable -and $workStable -and $headStable -eq $workStable) {
            git restore --staged -- $rel
            if ($LASTEXITCODE -ne 0) { throw "git restore --staged failed for $rel" }
            Write-Log "Volatile-only manifest change ignored: $rel"
        }
    }

    # README legitimately changes when any app was rebuilt (SHA column). Only
    # the legacy "sync everything" mode without a selection drops it.
    if ($targetKeys.Count -eq 0) {
        git restore --staged -- README.md 2>$null
        git checkout -- README.md 2>$null
    }

    git diff --cached --quiet
    if ($LASTEXITCODE -eq 0) {
        Write-Log 'No tracked state changes to commit; skipping.'
        exit 0
    }

    $staged = @(git diff --cached --name-only)
    Write-Log "Staged $($staged.Count) file(s): $($staged -join ', ')"

    git config user.name  'github-actions[bot]'
    git config user.email '41898282+github-actions[bot]@users.noreply.github.com'
    $msg = "ci: sync built versions and manifests ($(Get-Date -Format 'yyyy-MM-dd HH:mm'))"
    git commit -m $msg
    if ($LASTEXITCODE -ne 0) { throw "git commit failed (exit $LASTEXITCODE)" }

    if ($NoPush) {
        Write-Log "NoPush: commit created locally, not pushed."
        exit 0
    }

    git push origin HEAD:main
    if ($LASTEXITCODE -ne 0) { throw "git push failed (exit $LASTEXITCODE)" }
    Write-Log "Pushed synced state to origin/main." 'OK'
} finally {
    Pop-Location
}
