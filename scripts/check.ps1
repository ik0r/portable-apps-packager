<#
.SYNOPSIS
  Check all configured apps for newer upstream versions.
.PARAMETER App
  Optional: check a single app config name (without .json).
#>
param([string]$App)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

$tools = Get-ToolPaths
New-Item -ItemType Directory -Path $tools.LogsDir -Force | Out-Null
$script:LogFile = Join-Path $tools.LogsDir ('check-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.log')

function Compare-Version {
    param([string]$A, [string]$B)
    try { return ([version]$A) -gt ([version]$B) } catch { return $false }
}

$appDirs = Get-AppDirs -Name $App

$rows = @()
foreach ($appDir in $appDirs) {
    $c = Read-AppConfig -AppDir $appDir.FullName
    try {
        $latest = Resolve-VersionSource -Config $c -VersionOnly
        $cur = $c.InstalledVersion
        $need = Compare-Version $latest.Version $cur
        $rows += [pscustomobject]@{
            App = $c.Id
            Installed = $cur
            Latest = $latest.Version
            Update = if ($need) { 'YES' } else { 'no' }
            Released = $latest.ReleaseDate
        }
        Write-Log "$($c.Id): installed=$cur latest=$($latest.Version) update=$need"
    } catch {
        Write-Log "$($c.Id): ERROR - $_" 'ERROR'
        $rows += [pscustomobject]@{ App = $c.Id; Installed = $c.InstalledVersion; Latest = 'ERR'; Update = '?'; Released = $_ }
    }
}

Write-Host ""
$rows | Format-Table -AutoSize | Out-Host
$rows | ConvertTo-Json | Out-File (Join-Path $tools.LogsDir 'check-latest.json') -Encoding UTF8
Write-Log "Report written to logs\check-latest.json"
