# Shared test helpers. Dot-source this INSIDE every It block: Pester 5 runs each
# It in a fresh scope, so definitions made at file level are not visible there.
$repoRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $repoRoot 'scripts\common.ps1')

$script:SkipMain = $true
. (Join-Path $repoRoot 'scripts\check.ps1')
# detect.ps1 honours the same SkipMain guard; loading it only defines its
# main function, so the pure helpers from common.ps1 stay network-free.
$script:SkipMain = $true
. (Join-Path $repoRoot 'scripts\detect.ps1')

function Assert-Equal {
    param($Actual, $Expected, [string]$Message)
    if ($Actual -ne $Expected) { throw "$Message (expected '$Expected', got '$Actual')" }
}

function Remove-TestPath {
    param([string]$Path)
    if ($Path -and (Test-Path -LiteralPath $Path)) {
        Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue
    }
}

$baseConfig = @'
{
  "Id": "FixturePortable",
  "Name": "Fixture",
  "AppDirName": "Fixture",
  "Category": "Utilities",
  "License": { "Shareable": true, "OpenSource": false, "Freeware": true, "CommercialUse": true },
  "version": { "probe": "fixed", "installed": "1.0.0" },
  "bytes": { "source": "localDir", "path": "files" },
  "shape": { "type": "directory", "mainExe": "Fixture.exe" }
}
'@

function New-ConfigFixture {
    param([string]$Json)
    $tmp = Join-Path $env:TEMP ('pap_cfg_' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmp -Force | Out-Null
    if (-not $Json) { $Json = $baseConfig }
    Set-Content -LiteralPath (Join-Path $tmp 'config.json') -Value $Json -Encoding UTF8
    return $tmp
}

function New-StatusFixture {
    param([string]$ReadmeLineEnding = "`n")
    $root = Join-Path $env:TEMP ('pap_status_' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path (Join-Path $root 'apps\AppA') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $root 'apps\AppB') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $root 'output') -Force | Out-Null

    foreach ($pair in @(@('AppA', 'App A'), @('AppB', 'App B'))) {
        $cfg = [ordered]@{
            Id = $pair[0]; Name = $pair[1]; AppDirName = $pair[0]; MainExe = "$($pair[0]).exe"
            Category = 'Utilities'; License = [ordered]@{ Shareable = $true; OpenSource = $false; Freeware = $true; CommercialUse = $true }
            VersionSource = [ordered]@{ Type = 'Manual' }; InstalledVersion = '1.0'
        }
        Set-Content -LiteralPath (Join-Path $root "apps\$($pair[0])\config.json") -Value ($cfg | ConvertTo-Json -Depth 5) -Encoding UTF8
    }

    $lines = @(
        '# portable-apps-packager',
        '',
        '## Status (ASCII fixture)',
        '| App | Version | Package | SHA256 |',
        '|---|---:|---|---|',
        '| App A | 0.1 | `output\AppA_0.1.paf.exe` | `aaaa` |',
        '| App B | 0.2 | `output\AppB_0.2.paf.exe` | `bbbb` |',
        '',
        '## Quick start',
        ''
    )
    $readme = Join-Path $root 'README.md'
    [System.IO.File]::WriteAllText($readme, ($lines -join $ReadmeLineEnding))
    return [pscustomobject]@{
        Root = $root; Readme = $readme
        Tools = [pscustomobject]@{ Root = $root; AppsDir = (Join-Path $root 'apps'); OutputDir = (Join-Path $root 'output') }
    }
}

function New-FakePackage {
    param([object]$Fixture, [string]$AppId, [string]$Name, [string]$Version)
    $file = Join-Path $Fixture.Tools.OutputDir "${AppId}_${Version}.paf.exe"
    [System.IO.File]::WriteAllText($file, "fake-$AppId-$Version-$([guid]::NewGuid().ToString('N'))")
    $hash = Get-FileHashSHA256 $file
    $mf = [ordered]@{
        schema = 1; appId = $AppId; name = $Name; version = $Version
        packageSha256 = $hash; sourceKind = 'downloaded'; hashOrigin = 'github-digest'
    }
    [System.IO.File]::WriteAllText("$file.manifest.json", (($mf | ConvertTo-Json -Depth 5) + "`n"))
    return $file
}
