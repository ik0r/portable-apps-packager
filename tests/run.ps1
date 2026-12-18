# Test runner: bypasses local execution policy and invokes all Pester specs.
# Usage: powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\run.ps1
$ErrorActionPreference = 'Stop'
Set-Location (Split-Path -Parent $PSScriptRoot)
$spec = Join-Path $PSScriptRoot 'pure-functions.Tests.ps1'
$r = Invoke-Pester -Script $spec -PassThru
if ($r.FailedCount -gt 0) { exit 1 }
if ($r.TotalCount -eq 0) { Write-Host 'No tests discovered'; exit 1 }
exit 0
