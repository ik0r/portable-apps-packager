<#
.SYNOPSIS
  Check all configured apps for newer upstream versions.
.PARAMETER App
  Optional: check a single app config name (without .json).
.PARAMETER RefreshHashes
  Offline: recompute SHA256 of every output\*.paf.exe and write them back into
  the README status table. Run after a build so the recorded hashes never drift.
.PARAMETER FailOnUpdate
  Exit with code 1 when any app has an update available or a check error.
  Off by default for interactive use; enable it in scheduled tasks / CI.
.PARAMETER MarkInstalled
  With -App <app>, write this version into that app's InstalledVersion field,
  then rebuild the README status table. Single source of truth for "installed".
#>
param([string]$App, [switch]$RefreshHashes, [switch]$FailOnUpdate, [string]$MarkInstalled)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

$tools = Get-ToolPaths
New-Item -ItemType Directory -Path $tools.LogsDir -Force | Out-Null
$script:LogFile = Join-Path $tools.LogsDir ('check-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.log')

function Compare-Version {
    param([string]$A, [string]$B)
    # Normalize to numeric dotted form before [version]: raw tags like
    # "2.4-rc07" cannot be cast to [version] (throws -> silently "no update").
    # Get-SemVer extracts "2.4" so rc/nightly tags compare by their numeric core.
    try { return ([version](Get-SemVer $A)) -gt ([version](Get-SemVer $B)) } catch { return $false }
}

# Rebuild the README status table from data, not hand edits. For each produced
# .paf.exe we prefer its build manifest (name/version/hash provenance), falling
# back to parsing "<AppId>_<version>.paf.exe" + hashing the file directly. Rows
# are sorted by display name, so adding/removing/upgrading an app needs no manual
# table surgery and the hash can never drift from the actual artifact.
function Set-InstalledVersion {
    param([string]$AppName, [string]$Version, [object]$Tools)
    $cfgPath = Join-Path $Tools.AppsDir "$AppName\config.json"
    if (-not (Test-Path -LiteralPath $cfgPath)) { throw "App config not found: $cfgPath" }
    $text = [System.IO.File]::ReadAllText($cfgPath, (New-Object System.Text.UTF8Encoding($false)))
    $pattern = '("InstalledVersion"\s*:\s*")[^"]*(")'
    if (-not [regex]::IsMatch($text, $pattern)) { throw "InstalledVersion field not found in $cfgPath" }
    $newText = [regex]::Replace($text, $pattern, { param($m) $m.Groups[1].Value + $Version + $m.Groups[2].Value }, 1)
    if ($newText -eq $text) { Write-Log "InstalledVersion already $Version for $AppName"; return }
    Write-Utf8NoBom $cfgPath $newText
    Write-Log "InstalledVersion for $AppName set to $Version" 'OK'
}

function Update-ReadmeStatus {
    param([object]$Tools)
    $readme = Join-Path $Tools.Root 'README.md'
    if (-not (Test-Path -LiteralPath $readme)) { throw "README not found: $readme" }

    # app id -> config (display name, provenance) for manifest fallback/backfill.
    $cfgById = @{}
    foreach ($d in (Get-ChildItem -LiteralPath $Tools.AppsDir -Directory)) {
        $cfgPath = Join-Path $d.FullName 'config.json'
        if (Test-Path -LiteralPath $cfgPath) {
            try {
                $c = Get-Content -LiteralPath $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
                $cfgById[$c.Id] = $c
            } catch { }
        }
    }

    $rows = @()
    foreach ($p in @(Get-ChildItem -LiteralPath $Tools.OutputDir -Filter '*.paf.exe' -File)) {
        $hash = Get-FileHashSHA256 $p.FullName
        $manifestPath = "$($p.FullName).manifest.json"
        $name = $null; $version = $null; $id = $null
        if (Test-Path -LiteralPath $manifestPath) {
            try {
                $mf = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
                $name = $mf.name; $version = $mf.version; $id = $mf.appId
                if ($mf.packageSha256 -and $mf.packageSha256 -ne $hash) {
                    Write-Log "$($p.Name): manifest hash stale, using computed $hash" 'WARN'
                }
            } catch { }
        }
        if (-not $name -or -not $version) {
            # filename: <AppId>_<version>.paf.exe  (BaseName is "<AppId>_<version>.paf")
            $stem = $p.BaseName -replace '\.paf$', ''
            if ($stem -match '^(.+)_([^_]+)$') {
                $version = $Matches[2]
                $id = $Matches[1]
            } else {
                $id = $p.BaseName; $version = '?'
            }
            $name = if ($cfgById.ContainsKey($id)) { $cfgById[$id].Name } else { $id }
            # Backfill a manifest so every artifact has machine-readable provenance
            # without rebuilding the installer. Marked 'backfilled' for honesty.
            $cfg = if ($cfgById.ContainsKey($id)) { $cfgById[$id] } else { $null }
            $backfill = [ordered]@{
                schema = 1; backfilled = $true
                appId = $id; name = $name; version = $version
                buildTime = $p.LastWriteTime.ToString('o')
                sourceKind = 'unknown'
                upstreamUrl = if ($cfg) { $cfg.CurrentDownloadUrl } else { $null }
                upstreamSha256 = if ($cfg) { $cfg.ExpectedSha256 } else { $null }
                hashOrigin = 'none'
                packageFile = $p.Name; packageSha256 = $hash
                toolchainSha256 = @{}
            }
            Write-Utf8NoBom $manifestPath (($backfill | ConvertTo-Json -Depth 6) + "`n")
            Write-Log "Backfilled manifest: $manifestPath"
        }
        $rows += [pscustomobject]@{ Name = $name; Version = $version; File = $p.Name; Sha = $hash }
    }
    $rows = @($rows | Sort-Object Name)

    $dataLines = @()
    foreach ($r in $rows) {
        $dataLines += "| $($r.Name) | $($r.Version) | ``output\$($r.File)`` | ``$($r.Sha)`` |"
    }

    $text = [System.IO.File]::ReadAllText($readme, (New-Object System.Text.UTF8Encoding($false)))
    # Anchor on the ASCII-only separator row (PS 5.1 misreads non-ASCII
    # literals in UTF-8-no-BOM scripts, so avoid Chinese in the pattern).
    $textLines = $text -split "`n"
    $sep = -1
    for ($i = 0; $i -lt $textLines.Count; $i++) {
        if ($textLines[$i] -match '^\|[-:|]+\|\s*$') { $sep = $i; break }
    }
    if ($sep -lt 1 -or $textLines[$sep - 1] -notmatch '^\|') { throw "README status table not found" }
    $end = $sep + 1
    while ($end -lt $textLines.Count -and $textLines[$end] -match '^\|') { $end++ }
    $newLines = @()
    $newLines += $textLines[0..$sep]                 # heading + blank + header + separator
    $newLines += $dataLines
    $newLines += $textLines[$end..($textLines.Count - 1)]
    $newText = $newLines -join "`n"
    if ($newText -ne $text) {
        Write-Utf8NoBom $readme $newText
        Write-Log "README status table rebuilt: $($rows.Count) app(s), sorted by name" 'OK'
    } else {
        Write-Log "README status table already current ($($rows.Count) app(s))"
    }
}

if ($MarkInstalled) {
    if (-not $App) { throw "-MarkInstalled requires -App <name>" }
    Set-InstalledVersion -AppName $App -Version $MarkInstalled -Tools $tools
    Update-ReadmeStatus -Tools $tools
    return
}

if ($RefreshHashes) {
    Update-ReadmeStatus -Tools $tools
    return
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

if ($FailOnUpdate) {
    $attention = @($rows | Where-Object { $_.Update -eq 'YES' -or $_.Update -eq '?' })
    if ($attention.Count -gt 0) {
        Write-Log "$($attention.Count) app(s) need attention: $(($attention.App) -join ', ')" 'ERROR'
        exit 1
    }
}
exit 0
