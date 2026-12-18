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
#>
param([string]$App, [switch]$RefreshHashes, [switch]$FailOnUpdate)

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

# Recompute the SHA256 of every built package and write it into the README
# status table, matching rows by the backticked output\...paf.exe filename.
# The hash is the only mutable cell; the rest of the table is left untouched.
function Update-ReadmeHashes {
    param([object]$Tools)
    $readme = Join-Path $Tools.Root 'README.md'
    if (-not (Test-Path -LiteralPath $readme)) { throw "README not found: $readme" }
    $text = [System.IO.File]::ReadAllText($readme, (New-Object System.Text.UTF8Encoding($false)))
    $products = @(Get-ChildItem -LiteralPath $Tools.OutputDir -Filter '*.paf.exe' -File)
    $updated = 0
    foreach ($p in $products) {
        $hash = Get-FileHashSHA256 $p.FullName
        # Row shape: | Name | version | `output\<file>.paf.exe` | `<64 hex>` |
        $pattern = '(?m)^(\|[^|]*\|\s*[^|]*\|\s*`' + [regex]::Escape("output\$($p.Name)") + '`\s*\|\s*`)([0-9a-fA-F]{64})(`)'
        $m = [regex]::Match($text, $pattern)
        if (-not $m.Success) { Write-Log "README row not found for $($p.Name), skipping" 'WARN'; continue }
        if ($m.Groups[2].Value -eq $hash) { continue }
        $replacement = $m.Groups[1].Value + $hash + $m.Groups[3].Value
        $text = $text.Substring(0, $m.Index) + $replacement + $text.Substring($m.Index + $m.Length)
        $updated++
        Write-Log "$($p.Name): $($m.Groups[2].Value) -> $hash"
    }
    Write-Utf8NoBom $readme $text
    Write-Log "README hashes refreshed: $updated updated, $($products.Count) packages found" 'OK'
}

if ($RefreshHashes) {
    Update-ReadmeHashes -Tools $tools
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
