<#
.SYNOPSIS
  After a successful CI build+Release, sync resolved versions back into the repo
  and commit the tracked state so a local build/push is no longer needed.
.DESCRIPTION
  Runs only in GitHub Actions (after the per-app build/Release jobs). Reads
  logs\check-latest.json (produced by detect.ps1 and uploaded as an artifact)
  and - when -Apps is given - restricts the sync to apps that were ACTUALLY
  built this run. A failed or skipped app is never marked as installed.

  It then:
    1. Writes version.installed in each built app's config.json to that Latest.
    2. Refreshes the README status table from the freshly built output\ packages
       (check.ps1 -RefreshHashes; offline, reads manifests + .paf.exe only).
    3. Stages ONLY tracked state files: apps\*\config.json, README.md and
       output\*.manifest.json. .paf.exe stays gitignored (Releases are the
       distribution channel). Build.ps1 already removed stale old manifests.
    4. Commits (if anything changed) and pushes to the current branch using
       GITHUB_TOKEN (actions/checkout persists credentials by default).

  Manifest-only volatile changes (buildTime/verifiedAt/packageSha256) are
  unstaged, so a force-rebuild does not pile up meaningless commits. README is
  kept whenever a build happened (its SHA256 column legitimately changes).

  Detect's fingerprint normalizes version.installed away, so writing installed
  back cannot invalidate its own tag. Pushes made with GITHUB_TOKEN do not
  re-trigger workflows, so no build loop.
.PARAMETER Apps
  Comma-separated config Ids that were built this run (detect.ps1 outputs them
  as `appids`). App directory names are also accepted. Empty means "all rows
  in the report" (legacy behaviour, useful for a local dry-run).
.PARAMETER DryRun
  Do not modify files or git; report what would be synced/committed.
.PARAMETER NoPush
  Commit locally but do not push (useful for verifying the commit contents).
#>
param(
    [string]$Apps = '',
    [switch]$DryRun,
    [switch]$NoPush
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

# Strip volatile build metadata before comparing a manifest against the last
# committed copy. buildTime/verifiedAt are wall-clock timestamps and
# packageSha256 can differ between byte-identical rebuilds because the 7-Zip
# SFX stores file mtimes. None of them describe WHAT was built (that is
# version / upstreamSha256 / toolchainSha256 / buildInputsSha256), so a change
# limited to these fields must not create a commit on every force-rebuild.
function Get-StableManifestText {
    param([string]$Json)
    try {
        $obj = ConvertFrom-Json -InputObject $Json
        foreach ($name in @('buildTime', 'verifiedAt', 'packageSha256')) {
            $obj.PSObject.Properties.Remove($name)
        }
        return ($obj | ConvertTo-Json -Depth 8 -Compress)
    } catch {
        return $null
    }
}

$tools = Get-ToolPaths
$reportPath = Join-Path $tools.LogsDir 'check-latest.json'
if (-not (Test-Path -LiteralPath $reportPath)) {
    throw "Version report not found: $reportPath (run check.ps1 in the detect step first)"
}

# PS 5.1: assign before @() -- inline @(ConvertFrom-Json ...) yields one item.
$parsed = ConvertFrom-Json -InputObject (Get-Content -LiteralPath $reportPath -Raw -Encoding UTF8)
$rows = @($parsed)
if ($rows.Count -eq 0) { throw 'check-latest.json has no rows' }

# Restrict the sync to apps that were actually built. detect.ps1 already drops
# apps whose version probe failed, but be defensive if an older report is used.
$targetKeys = @()
if ($Apps) {
    foreach ($token in ($Apps -split ',')) {
        $k = $token.Trim().ToLowerInvariant()
        if ($k) { $targetKeys += $k }
    }
}
$allowedIds = @()
if ($targetKeys.Count -gt 0) {
    # detect.ps1 emits config Ids (check-latest.json uses App = Id), but accept
    # app directory names too so a manual -Apps pixpin works locally.
    foreach ($d in (Get-ChildItem -LiteralPath $tools.AppsDir -Directory)) {
        $cfgPath = Join-Path $d.FullName 'config.json'
        if (-not (Test-Path -LiteralPath $cfgPath)) { continue }
        $id = [string]((Get-Content -LiteralPath $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json).Id)
        if ($targetKeys -contains $d.Name.ToLowerInvariant() -or $targetKeys -contains $id.ToLowerInvariant()) {
            $allowedIds += $id
        }
    }
    $allowedIds += $targetKeys
    $rows = @($rows | Where-Object {
        $appId = ([string]$_.App).ToLowerInvariant()
        @($allowedIds | Where-Object { ([string]$_).ToLowerInvariant() -eq $appId }).Count -gt 0
    })
    if ($rows.Count -eq 0) { throw "No version rows match built apps: $Apps" }
}

$bad = @($rows | Where-Object { $_.Latest -eq 'ERR' -or $_.Latest -eq '?' -or -not $_.Latest })
if ($bad.Count -gt 0) {
    throw "Refusing to sync unresolved versions: $(($bad.App) -join ', ')"
}

# Map config.Id -> resolved Latest. Duplicates would mean two configs claim one
# Id; fail loudly rather than silently pick one.
$latestById = @{}
foreach ($r in $rows) {
    $id = [string]$r.App
    if ($latestById.ContainsKey($id)) { throw "Duplicate app id in version report: $id" }
    $latestById[$id] = [string]$r.Latest
}

$synced = @()
foreach ($appDir in (Get-ChildItem -LiteralPath $tools.AppsDir -Directory)) {
    if ($appDir.Name -eq '_template') { continue }
    $cfgPath = Join-Path $appDir.FullName 'config.json'
    if (-not (Test-Path -LiteralPath $cfgPath)) { continue }
    $cfg = Read-AppConfig -AppDir $appDir.FullName
    if (-not $cfg.Id -or -not $latestById.ContainsKey($cfg.Id)) {
        # With -Apps this is expected for every unbuilt app; do not spam CI logs.
        if ($targetKeys.Count -eq 0) {
            Write-Log "No version report row for $($appDir.Name) (id=$($cfg.Id)); leaving config unchanged" 'WARN'
        }
        continue
    }
    $latest = $latestById[$cfg.Id]
    if ($cfg.InstalledVersion -eq $latest) { continue }

    if ($DryRun) {
        Write-Log "[DryRun] $($cfg.Id): installed $($cfg.InstalledVersion) -> $latest"
    } else {
        # All 3D configs store the version at version.installed. Set-ConfigJsonProperty
        # edits only that JSON property line, preserving notes and formatting.
        Set-ConfigJsonProperty -Path $cfgPath -Property 'installed' -Value $latest
        Write-Log "Synced $($cfg.Id): installed -> $latest" 'OK'
    }
    $synced += "$($cfg.Id)=$latest"
}

if (-not $DryRun) {
    # Offline: recompute README status rows from the built packages/manifests.
    & (Join-Path $PSScriptRoot 'check.ps1') -RefreshHashes
    if ($LASTEXITCODE -ne 0) { throw "check.ps1 -RefreshHashes failed (exit $LASTEXITCODE)" }
}

Write-Log "Version sync: $($synced.Count) app(s) updated; DryRun=$DryRun"

if ($DryRun) { exit 0 }

# Stage only tracked state. Quoted pathspecs are expanded by git, not PowerShell.
Push-Location $tools.Root
try {
    git add -A -- 'apps/*/config.json' 'README.md' 'output/*.manifest.json'
    if ($LASTEXITCODE -ne 0) { throw "git add failed (exit $LASTEXITCODE)" }

    # Force-rebuild of an unchanged version set regenerates every manifest with
    # a fresh buildTime/verifiedAt (and possibly a different packageSha256).
    # Unstage any manifest whose ONLY differences from HEAD are those volatile
    # fields, so repeated force runs do not pile up one commit each. New files
    # and deletions are kept staged; genuine changes (version, hashes, source,
    # toolchain, buildInputs) still produce a commit. The Release asset already
    # uploaded above keeps the real build timestamps.
    $stagedManifests = @(git diff --cached --name-only -- 'output/*.manifest.json')
    foreach ($rel in $stagedManifests) {
        $workPath = Join-Path $tools.Root $rel
        if (-not (Test-Path -LiteralPath $workPath)) { continue }  # deletion: keep
        # ls-tree returns empty (no stderr) for a path absent from HEAD, unlike
        # `git show`/`cat-file -e` which emit a fatal error that becomes a
        # terminating error under $ErrorActionPreference='Stop'.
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

    # README's SHA256 column changes whenever an app was rebuilt (the 7-Zip
    # SFX embeds file mtimes). With per-app builds a run only happens when a
    # version/resource/input changed, so that README update is meaningful and
    # must be committed. Only a legacy no-app selection skips it.
    if ($targetKeys.Count -eq 0) {
        git restore --staged -- README.md 2>$null
        git checkout -- README.md 2>$null
    }

    # No changes (e.g. force-rebuild of an unchanged version set): nothing to do.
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
