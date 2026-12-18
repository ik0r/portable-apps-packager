<#
.SYNOPSIS
  Report (and optionally remove) old per-build staging directories.
.DESCRIPTION
  Every build creates a unique staging\<AppId>_<timestamp>\ folder and never
  deletes earlier ones. This script lists the reclaimable folders and their
  sizes. It is DRY-RUN by default: nothing is removed unless -Apply is passed.
  Only direct subdirectories of staging\ whose names end with a build timestamp
  (<AppId>_<yyyyMMdd-HHmmss> or <AppId>_verify_<yyyyMMdd-HHmmss>) are considered,
  so unrelated content is untouched.
.PARAMETER Keep
  Number of most-recent staging directories to preserve per app id (default 2).
.PARAMETER App
  Optional app id name to restrict cleanup to (e.g. DeskflowPortable).
.PARAMETER Apply
  Actually delete the reported directories. Without it, only a report is shown.
#>
param(
    [int]$Keep = 2,
    [string]$App,
    [switch]$Apply
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

$tools = Get-ToolPaths
if (-not (Test-Path -LiteralPath $tools.StagingDir -PathType Container)) {
    Write-Log "No staging directory at $($tools.StagingDir)" 'OK'
    return
}

# Only direct child dirs with a trailing build timestamp are build/verify stages.
$all = @(Get-ChildItem -LiteralPath $tools.StagingDir -Directory | Where-Object {
    $_.Name -match '_\d{8}-\d{6}$'
})
if ($App) { $all = @($all | Where-Object { $_.Name -like "${App}_*" }) }

function Get-DirSize {
    param([string]$Path)
    $bytes = 0
    Get-ChildItem -LiteralPath $Path -Recurse -File -Force -ErrorAction SilentlyContinue | ForEach-Object { $bytes += $_.Length }
    return $bytes
}

# Group by app id (everything before the underscore-timestamp) and keep the
# newest $Keep by name (timestamp suffix sorts lexicographically = chronologically).
$groups = $all | Group-Object { $_.Name -replace '_\d{8}-\d{6}$', '' }
$remove = @()
foreach ($g in $groups) {
    $sorted = @($g.Group | Sort-Object Name -Descending)
    if ($sorted.Count -le $Keep) { continue }
    $remove += $sorted | Select-Object -Skip $Keep
}

if ($remove.Count -eq 0) {
    Write-Log "Nothing to clean: $(@($all).Count) staging dir(s), keeping newest $Keep per app." 'OK'
    return
}

$total = 0
Write-Host ""
Write-Host "Staging cleanup candidate(s) (keeping newest $Keep per app):"
$rows = foreach ($d in ($remove | Sort-Object Name)) {
    $size = Get-DirSize -Path $d.FullName
    $total += $size
    [pscustomobject]@{
        Directory = $d.Name
        MiB       = [math]::Round($size / 1MB, 1)
        LastWrite = $d.LastWriteTime.ToString('yyyy-MM-dd HH:mm')
    }
}
$rows | Format-Table -AutoSize | Out-Host
Write-Host ("Total reclaimable: {0:N1} MiB across {1} dir(s)" -f ($total / 1MB), $remove.Count)

if (-not $Apply) {
    Write-Log "DRY-RUN only. Re-run with -Apply to delete these directories." 'WARN'
    return
}

foreach ($d in $remove) {
    try {
        Remove-Item -LiteralPath $d.FullName -Recurse -Force
        Write-Log "Removed $($d.Name)" 'OK'
    } catch {
        Write-Log "Failed to remove $($d.Name): $_" 'ERROR'
    }
}
Write-Log "Cleanup done. Reclaimed ~$([math]::Round($total / 1MB, 1)) MiB." 'OK'
