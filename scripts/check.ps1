<#
.SYNOPSIS
  Check all configured apps for newer upstream versions.
.PARAMETER App
  Optional: check a single app config name (without .json).
.PARAMETER FailOnUpdate
  Exit with code 1 when any app has an update available or a check error.
  Off by default for interactive use; enable it in scheduled tasks / CI.
.PARAMETER MarkInstalled
  With -App <app>, write this version into that app's InstalledVersion field
  (version.installed in a 3D config). Single source of truth for "installed".
#>
param(
    [string]$App,
    [switch]$FailOnUpdate,
    [string]$MarkInstalled
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

# Compare-Version now lives in common.ps1 (shared with the version resolvers).

function Set-InstalledVersion {
    param([string]$AppName, [string]$Version, [object]$Tools)
    $cfgPath = Join-Path $Tools.AppsDir "$AppName\config.json"
    if (-not (Test-Path -LiteralPath $cfgPath)) { throw "App config not found: $cfgPath" }
    # 3D config stores the version at version.installed (nested). Fall back to
    # the legacy top-level InstalledVersion for old checkouts so -MarkInstalled
    # keeps working during a mixed migration.
    $raw = Get-Content -LiteralPath $cfgPath -Raw -Encoding UTF8
    $dimCfg = $raw | ConvertFrom-Json
    if ($dimCfg.PSObject.Properties['version']) {
        Set-ConfigJsonProperty -Path $cfgPath -Property 'installed' -Value $Version
    } else {
        Set-ConfigJsonProperty -Path $cfgPath -Property 'InstalledVersion' -Value $Version
    }
}

function Invoke-CheckMain {
    $tools = Get-ToolPaths
    New-Item -ItemType Directory -Path $tools.LogsDir -Force | Out-Null
    $script:LogFile = Join-Path $tools.LogsDir ('check-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.log')

    if ($MarkInstalled) {
        if (-not $App) { throw "-MarkInstalled requires -App <name>" }
        Set-InstalledVersion -AppName $App -Version $MarkInstalled -Tools $tools
        # Explicit exit code: callers relay $LASTEXITCODE and a stale value from
        # an earlier native command would otherwise look like a failure.
        exit 0
    }

    $appDirs = Get-AppDirs -Name $App
    $rows = @()
    foreach ($appDir in $appDirs) {
        $id = $appDir.Name
        $installed = $null
        # Config validation can throw (Assert-AppConfig). Keep it in the try so
        # one bad app config does not abort the whole check run.
        try {
            $c = Read-AppConfig -AppDir $appDir.FullName
            $id = $c.Id
            $installed = $c.InstalledVersion
            $latest = Resolve-VersionSource -Config $c -VersionOnly
            $need = Compare-Version $latest.Version $installed
            $rows += [pscustomobject]@{
                App = $id
                Installed = $installed
                Latest = $latest.Version
                Update = if ($need) { 'YES' } else { 'no' }
                Released = $latest.ReleaseDate
            }
            Write-Log "$id`: installed=$installed latest=$($latest.Version) update=$need"
        } catch {
            Write-Log "$id`: ERROR - $_" 'ERROR'
            $rows += [pscustomobject]@{ App = $id; Installed = $installed; Latest = 'ERR'; Update = '?'; Released = $_ }
        }
    }

    Write-Host ""
    $rows | Format-Table -AutoSize | Out-Host
    $rows | ConvertTo-Json | Out-File (Join-Path $tools.LogsDir 'check-latest.json') -Encoding UTF8
    Write-Log "Report written to logs\check-latest.json"

    if ($FailOnUpdate) {
        $attention = @($rows | Where-Object { $_.Update -eq 'YES' -or $_.Update -eq '?' })
        if ($attention.Count -gt 0) {
            Write-Log "$($attention.Count) app(s) need attention: $(($attention.App) -join ', ')" 'ERROR'
            exit 1
        }
    }
    exit 0
}

# Dot-sourcing (tests) only loads the functions; direct invocation runs main.
# $script:SkipMain is an extra safety valve for test harnesses.
if ($MyInvocation.InvocationName -ne '.' -and -not $script:SkipMain) { Invoke-CheckMain }
