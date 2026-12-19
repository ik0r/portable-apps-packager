<#
.SYNOPSIS
  After a successful CI build+Release, sync resolved versions back into the repo
  and commit the tracked state so a local build/push is no longer needed.
.DESCRIPTION
  Runs only in GitHub Actions (after publish). Reads logs\check-latest.json
  (produced by check.ps1 in the detect step) for each app's resolved Latest
  version, then:
    1. Writes version.installed in every apps\*\config.json to that Latest.
    2. Refreshes the README status table from the freshly built output\ packages
       (check.ps1 -RefreshHashes; offline, reads manifests + .paf.exe only).
    3. Stages ONLY tracked state files: apps\*\config.json, README.md and
       output\*.manifest.json. .paf.exe stays gitignored (Releases are the
       distribution channel). Build.ps1 already removed stale old manifests.
    4. Commits (if anything changed) and pushes to the current branch using
       GITHUB_TOKEN (actions/checkout persists credentials by default).

  Detect's tag fingerprint is based on Latest, so writing installed back does
  not change it: the next scheduled run still skips an unchanged version set.
  Pushes made with GITHUB_TOKEN do not re-trigger workflows, so no build loop.
.PARAMETER DryRun
  Do not modify files or git; report what would be synced/committed.
.PARAMETER NoPush
  Commit locally but do not push (useful for verifying the commit contents).
#>
param(
    [switch]$DryRun,
    [switch]$NoPush
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

$tools = Get-ToolPaths
$reportPath = Join-Path $tools.LogsDir 'check-latest.json'
if (-not (Test-Path -LiteralPath $reportPath)) {
    throw "Version report not found: $reportPath (run check.ps1 in the detect step first)"
}

# PS 5.1: assign before @() -- inline @(ConvertFrom-Json ...) yields one item.
$parsed = ConvertFrom-Json -InputObject (Get-Content -LiteralPath $reportPath -Raw -Encoding UTF8)
$rows = @($parsed)
if ($rows.Count -eq 0) { throw 'check-latest.json has no rows' }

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
        Write-Log "No version report row for $($appDir.Name) (id=$($cfg.Id)); leaving config unchanged" 'WARN'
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
