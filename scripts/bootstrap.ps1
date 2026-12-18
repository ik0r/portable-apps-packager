<#
.SYNOPSIS
  Verify (and, if missing, re-fetch) the bundled PortableApps.com official tools.
.DESCRIPTION
  The tools live in src/tools/. If a directory is missing, this script downloads
  the official package, verifies its SHA256, and extracts it with 7-Zip.
  If everything is present, it only verifies expected key files exist.
#>
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

$tools = Get-ToolPaths
$cache = Join-Path $tools.Root 'src\tool-packages'
New-Item -ItemType Directory -Path $cache -Force | Out-Null

# Shared with build.ps1 so manifest fingerprints reference the exact pinned
# package hashes bootstrap actually verifies.
$specs = Get-BootstrapToolSpecs

$seven = Ensure-SevenZip

foreach ($s in $specs) {
    $keyPath = Join-Path $s.Dest $s.Key
    if (Test-Path $keyPath) {
        Write-Log "$($s.Name): OK (already present)" 'OK'
        continue
    }
    Write-Log "$($s.Name): missing, fetching..."
    $pkg = Join-Path $cache $s.File
    Invoke-Download -Url $s.Url -Destination $pkg -Sha256 $s.Sha -ShaSource 'tool-pin' | Out-Null
    Write-Log "$($s.Name): SHA256 verified" 'OK'
    New-Item -ItemType Directory -Path $s.Dest -Force | Out-Null
    if ($pkg.EndsWith('.zip')) {
        & $seven x -y "-o$($s.Dest)" $pkg | Out-Null
    } else {
        & $seven x -y -tnsis "-o$($s.Dest)" $pkg | Out-Null
    }
    if (-not (Test-Path $keyPath)) { throw "$($s.Name): extraction did not produce $keyPath" }
    Write-Log "$($s.Name): extracted OK" 'OK'
}

Write-Log 'All tools ready.' 'OK'
