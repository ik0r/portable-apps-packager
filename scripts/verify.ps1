<#
.SYNOPSIS
  Post-build self-check: verify a .paf.exe's structure against its config.
.DESCRIPTION
  Uses 7-Zip to list/extract installer internals and asserts the PAF contract:
  required ini files, launcher exe, ProgramExecutable really present, appinfo
  identity/version, legal Data keys, and no runtime data dirs shipped in App\.
  Can be called standalone or automatically after a build (-Verify).
.PARAMETER App
  Config name in apps\. Resolves the newest output package for that app.
.PARAMETER Package
  Explicit path to a .paf.exe (overrides -App resolution).
.PARAMETER Quiet
  Only print failures and the final verdict.
#>
param([string]$App, [string]$Package, [switch]$Quiet)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

$tools = Get-ToolPaths
$errors = @()
$checks = 0

function Assert-Check {
    param([string]$Desc, [bool]$Ok, [string]$Detail = '')
    $script:checks++
    if ($Ok) {
        if (-not $Quiet) { Write-Log "  OK   $Desc" 'OK' }
    } else {
        $script:errors += "$Desc${Detail}"
        Write-Log "  FAIL $Desc${Detail}" 'ERROR'
    }
}

if (-not $Package -and -not $App) { throw "Provide -App <name> or -Package <path>" }
if (-not $Package) {
    $cfgDir = Join-Path $tools.AppsDir $App
    $cfg = Read-AppConfig -AppDir $cfgDir
    $candidates = @(Get-ChildItem -LiteralPath $tools.OutputDir -Filter "$($cfg.Id)_*.paf.exe" -File | Sort-Object LastWriteTime -Descending)
    if ($candidates.Count -eq 0) { throw "No package found for $($cfg.Id) in output\" }
    $Package = $candidates[0].FullName
}
if (-not (Test-Path -LiteralPath $Package -PathType Leaf)) { throw "Package not found: $Package" }

# Resolve config from the manifest beside the package, or from -App.
$manifestPath = "$Package.manifest.json"
$mf = $null
if (Test-Path -LiteralPath $manifestPath) {
    $mf = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
}
if ($mf -and $mf.appId) {
    $cfgDir = Join-Path $tools.AppsDir ($mf.appId -replace 'Portable$', '')
}
if (-not $cfgDir -or -not (Test-Path (Join-Path $cfgDir 'config.json'))) {
    # Fall back: locate a config whose Id equals the manifest appId or filename prefix.
    $id = if ($mf) { $mf.appId } else { ([System.IO.Path]::GetFileName($Package) -replace '_[^_]+$', '') }
    foreach ($d in (Get-ChildItem -LiteralPath $tools.AppsDir -Directory)) {
        $p = Join-Path $d.FullName 'config.json'
        if (Test-Path $p) {
            $c = Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($c.Id -eq $id) { $cfgDir = $d.FullName; break }
        }
    }
}
if (-not $cfgDir -or -not (Test-Path (Join-Path $cfgDir 'config.json'))) { throw "Cannot resolve config for $Package" }
$cfg = Read-AppConfig -AppDir $cfgDir
$id = $cfg.Id
$appdir = $cfg.AppDirName

Write-Log "Verifying: $Package"
Assert-Check "package non-empty" ((Get-Item $Package).Length -gt 10000)

# Manifest provenance must describe these exact bytes, not a previous build.
if ($mf) {
    $actualHash = Get-FileHashSHA256 $Package
    Assert-Check "manifest present" $true
    Assert-Check "manifest packageSha256 matches package" ($mf.packageSha256 -eq $actualHash) " ($($mf.packageSha256) vs $actualHash)"
} else {
    Assert-Check "manifest present" $false " ($manifestPath)"
}

# List all paths inside the installer.
$listing = & (Get-ToolPaths).SevenZip l -slt $Package 2>&1
$paths = @($listing | Where-Object { $_ -match '^Path = ' } | ForEach-Object { ($_ -replace '^Path = ', '') })
$pathSet = @{}
foreach ($p in $paths) { $pathSet[$p.Replace('/', '\')] = $true }
function Has-Path([string]$rel) { return $pathSet.ContainsKey($rel) }

Assert-Check "launcher exe present" (Has-Path "$id.exe")
Assert-Check "appinfo.ini present" (Has-Path 'App\AppInfo\appinfo.ini')
Assert-Check "installer.ini present" (Has-Path 'App\AppInfo\installer.ini')
Assert-Check "launcher ini present" (Has-Path "App\AppInfo\Launcher\$id.ini")
$mainRel = "App\$appdir\$($cfg.MainExe)"
Assert-Check "main executable present in App" (Has-Path $mainRel) " ($mainRel)"

# Extract just the three ini files to a temp dir for content checks.
# Keep the <AppId>_<timestamp> suffix so clean.ps1 can reclaim it if we crash.
$tmp = Join-Path $tools.StagingDir "${id}_verify_$(Get-Date -Format 'yyyyMMdd-HHmmss')"
New-Item -ItemType Directory -Path $tmp -Force | Out-Null
try {
    & (Get-ToolPaths).SevenZip x -y "-o$tmp" $Package 'App\AppInfo\*' | Out-Null
    $appIni = Join-Path $tmp 'App\AppInfo\appinfo.ini'
    $launchIni = Join-Path $tmp "App\AppInfo\Launcher\$id.ini"
    $installIni = Join-Path $tmp 'App\AppInfo\installer.ini'

    if (Test-Path $appIni) {
        $format = Read-IniSection -Path $appIni -Section 'Format'
        $details = Read-IniSection -Path $appIni -Section 'Details'
        $version = Read-IniSection -Path $appIni -Section 'Version'
        Assert-Check "PAF format type" ($format['Type'] -eq 'PortableAppsFormat')
        Assert-Check "AppId matches config" ($details['AppId'] -eq $id) " ($($details['AppId']))"
        Assert-Check "Category is legal" (@('Accessibility','Development','Education','Games','Graphics & Pictures','Internet','Music & Video','Office','Security','Utilities') -contains $details['Category'])
        $expectedVersion = if ($mf) { $mf.version } else { $cfg.InstalledVersion }
        Assert-Check "DisplayVersion matches manifest/config" ($version['DisplayVersion'] -eq $expectedVersion) " ($($version['DisplayVersion']) vs $expectedVersion)"
        $expectedPackageVersion = if ($cfg.PackageVersionOverride) { $cfg.PackageVersionOverride } else { ConvertTo-PackageVersion $expectedVersion }
        Assert-Check "PackageVersion is numeric 4-part" ($version['PackageVersion'] -match '^\d+\.\d+\.\d+\.\d+$') " ($($version['PackageVersion']))"
        Assert-Check "PackageVersion matches config/manifest" ($version['PackageVersion'] -eq $expectedPackageVersion) " ($($version['PackageVersion']) vs $expectedPackageVersion)"
    } else {
        Assert-Check "appinfo.ini extractable" $false
    }

    if (Test-Path $launchIni) {
        $launch = Read-IniSection -Path $launchIni -Section 'Launch'
        $prog = $launch['ProgramExecutable']
        Assert-Check "ProgramExecutable set" (-not [string]::IsNullOrEmpty($prog))
        if ($prog) {
            # ProgramExecutable is relative to App\ (e.g. "HashMyFiles\HashMyFiles.exe").
            $progNorm = $prog -replace '/', '\'
            $progRel = if ($progNorm.StartsWith('App\')) { $progNorm } else { "App\$progNorm" }
            Assert-Check "ProgramExecutable target in package" (Has-Path $progRel) " ($progRel)"
        }
        # DirectoriesMove/FilesMove keys must not use the reserved 'settings' key.
        $dirs = Read-IniSection -Path $launchIni -Section 'DirectoriesMove'
        $files = Read-IniSection -Path $launchIni -Section 'FilesMove'
        $reserved = @('settings', 'Documents', 'Desktop')
        $badKeys = @()
        foreach ($k in @($dirs.Keys) + @($files.Keys)) { if ($reserved -contains $k) { $badKeys += $k } }
        Assert-Check "no reserved Data keys" ($badKeys.Count -eq 0) " ($($badKeys -join ','))"
    } else {
        Assert-Check "launcher ini extractable" $false
    }

    if (Test-Path $installIni) {
        $preserveDirs = Read-IniSection -Path $installIni -Section 'DirectoriesToPreserve'
        $preserveFiles = Read-IniSection -Path $installIni -Section 'FilesToPreserve'
        $expectedDirs = @()
        foreach ($d in $cfg.DataDirectories) {
            $t = if ($d -is [string]) { $d } else { $d.Target }
            if ($t) { $expectedDirs += "App\$appdir\$t" }
        }
        $expectedFiles = @()
        foreach ($f in $cfg.DataFiles) { if ($f) { $expectedFiles += "App\$appdir\$f" } }
        $dirKeys = @($preserveDirs.Keys | Where-Object { $_ -match '^PreserveDirectory\d+$' })
        $fileKeys = @($preserveFiles.Keys | Where-Object { $_ -match '^PreserveFile\d+$' })
        Assert-Check "installer directory-preserve count" ($dirKeys.Count -eq $expectedDirs.Count) " ($($dirKeys.Count) vs $($expectedDirs.Count))"
        Assert-Check "installer file-preserve count" ($fileKeys.Count -eq $expectedFiles.Count) " ($($fileKeys.Count) vs $($expectedFiles.Count))"
        foreach ($expected in $expectedDirs) {
            Assert-Check "installer preserves directory $expected" ($preserveDirs.Values -contains $expected)
        }
        foreach ($expected in $expectedFiles) {
            Assert-Check "installer preserves file $expected" ($preserveFiles.Values -contains $expected)
        }
    } else {
        Assert-Check "installer.ini extractable" $false
    }

    # Seed files must really be inside the packaged App\DefaultData tree.
    foreach ($sd in $cfg.SeedDataFiles) {
        $to = if ($sd -is [string]) { $sd } else { $sd.To }
        if (-not $to) { continue }
        $seedRel = ("App\DefaultData\$to") -replace '/', '\'
        Assert-Check "seed data packaged: $to" (Has-Path $seedRel) " ($seedRel)"
    }

    # Directory mappings (DataDirectories Target) must NOT be shipped inside
    # App\<appdir>\ -- the launcher moves them from Data\. DataFiles are
    # different: they are default files intentionally shipped with the app.
    # Only check configured directory targets; an upstream-shipped folder
    # named "data" that is not a mapped runtime dir is legitimate.
    $appPrefix = "App\$appdir\"
    $mappedDirs = @()
    foreach ($d in $cfg.DataDirectories) {
        $t = if ($d -is [string]) { $d } else { $d.Target }
        if ($t) { $mappedDirs += $t }
    }
    $shippedData = @()
    foreach ($p in $paths) {
        $norm = $p.Replace('/', '\')
        if ($norm.StartsWith($appPrefix)) {
            $rest = $norm.Substring($appPrefix.Length)
            $first = ($rest -split '\\')[0]
            if ($mappedDirs -contains $first) { $shippedData += $first }
        }
    }
    $uniqueShipped = @($shippedData | Select-Object -Unique)
    Assert-Check "no mapped data dir shipped in App" ($uniqueShipped.Count -eq 0) " ($($uniqueShipped -join ','))"
} finally {
    if (Test-Path $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host ""
if ($errors.Count -gt 0) {
    Write-Log "VERIFY FAILED: $($errors.Count)/$checks checks failed -> $Package" 'ERROR'
    exit 1
}
Write-Log "VERIFY OK: $checks checks passed -> $Package" 'OK'
exit 0
