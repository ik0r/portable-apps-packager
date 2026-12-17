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

function Get-Latest {
    param([object]$Config)
    $vs = $Config.VersionSource
    if ($vs.Type -eq 'GitHub') {
        $r = Get-GitHubLatestRelease -Owner $vs.Owner -Repo $vs.Repo -TagPrefix $vs.TagPrefix
        return @{ Version = (Get-SemVer $r.tag_name); Date = $r.published_at }
    }
    if ($vs.Type -eq 'UrlYaml') {
        $text = Invoke-WebText -Uri $vs.VersionUrl
        $m = [regex]::Match($text, $vs.VersionRegex)
        if (-not $m.Success) { throw "Version regex did not match for $($Config.Id)" }
        $d = [regex]::Match($text, "releaseDate:\s*'([^']+)'")
        return @{ Version = (Get-SemVer $m.Groups[1].Value); Date = if ($d.Success) { $d.Groups[1].Value } else { '' } }
    }
    if ($vs.Type -eq 'UrlHtml') {
        $text = Invoke-WebText -Uri $vs.VersionUrl
        $m = [regex]::Match($text, $vs.VersionRegex)
        if (-not $m.Success) { throw "Version regex did not match for $($Config.Id)" }
        return @{ Version = (Get-SemVer $m.Groups[1].Value); Date = '' }
    }
    if ($vs.Type -eq 'Manual') {
        # Frozen upstream: InstalledVersion is the final version by definition.
        return @{ Version = $Config.InstalledVersion; Date = '' }
    }
    return @{ Version = '?'; Date = '' }
}

function Compare-Version {
    param([string]$A, [string]$B)
    try { return ([version]$A) -gt ([version]$B) } catch { return $false }
}

$appDirs = Get-AppDirs -Name $App

$rows = @()
foreach ($appDir in $appDirs) {
    $c = Read-AppConfig -AppDir $appDir.FullName
    try {
        $latest = Get-Latest -Config $c
        $cur = $c.InstalledVersion
        $need = Compare-Version $latest.Version $cur
        $rows += [pscustomobject]@{
            App = $c.Id
            Installed = $cur
            Latest = $latest.Version
            Update = if ($need) { 'YES' } else { 'no' }
            Released = $latest.Date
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
