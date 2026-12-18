# Test runner: bypasses local execution policy and invokes all Pester specs.
# Usage: powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\run.ps1
# Requires Pester 3.4+ (Pester 5 is supported; specs avoid version-specific syntax
# and dot-source tests\test-helpers.ps1 inside each It for Pester 5's fresh scope).
$ErrorActionPreference = 'Stop'
Set-Location (Split-Path -Parent $PSScriptRoot)

$pester = Get-Module -ListAvailable Pester | Sort-Object Version -Descending | Select-Object -First 1
if (-not $pester) {
    Write-Error 'Pester is required: Install-Module Pester -Scope CurrentUser (3.4+ works, 5.x supported)'
    exit 2
}
Import-Module $pester.Path -Force

$specs = @(Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.Tests.ps1' -File | Sort-Object Name | ForEach-Object { $_.FullName })
if ($specs.Count -eq 0) { Write-Error 'No *.Tests.ps1 specs found'; exit 2 }

if ($pester.Version.Major -ge 5) {
    $r = Invoke-Pester -Path $specs -PassThru -Output Detailed
} else {
    # Pester 3/4 use -Script; -Path/-Output are not available there.
    $r = Invoke-Pester -Script $specs -PassThru
}
if ($r.FailedCount -gt 0) { exit 1 }
if ($r.TotalCount -eq 0) { Write-Host 'No tests discovered'; exit 1 }
exit 0
