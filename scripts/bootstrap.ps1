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

$specs = @(
    @{
        Name = 'Launcher'
        Url  = 'https://downloads.sourceforge.net/portableapps/PortableApps.comLauncher_2.2.9.paf.exe'
        Sha  = '7bc93e47b885d5e953fa2082a2e65169ae98128026ac4d747f774a23bd01345b'
        File = 'PortableApps.comLauncher_2.2.9.paf.exe'
        Dest = $tools.LauncherTool
        Key  = 'Other\Source\PortableApps.comLauncher.nsi'
    },
    @{
        Name = 'Installer'
        Url  = 'https://downloads.sourceforge.net/portableapps/PortableApps.comInstaller_3.9.26.paf.exe'
        Sha  = '819cf1edd6203255804125849ef2444e431624c42d9d44daff2cb135ba3f26aa'
        File = 'PortableApps.comInstaller_3.9.26.paf.exe'
        Dest = $tools.InstallerTool
        Key  = 'App\installer\PortableApps.comInstaller.nsi'
    },
    @{
        Name = 'Template'
        Url  = 'https://downloads.sourceforge.net/portableapps/PortableApps.com_Application_Template_3.9.2.zip'
        Sha  = '8aaf17a33b3cc8e9bf759578e8664f15fbd0b08d4643abf003f7efa7021369f6'
        File = 'PortableApps.com_Application_Template_3.9.2.zip'
        Dest = (Join-Path $tools.Root 'src\tools\template')
        Key  = 'AppNamePortable\App\AppInfo\appinfo.ini'
    }
)

foreach ($s in $specs) {
    $keyPath = Join-Path $s.Dest $s.Key
    if (Test-Path $keyPath) {
        Write-Log "$($s.Name): OK (already present)" 'OK'
        continue
    }
    Write-Log "$($s.Name): missing, fetching..."
    $pkg = Join-Path $cache $s.File
    Invoke-Download -Url $s.Url -Destination $pkg | Out-Null
    $hash = Get-FileHashSHA256 $pkg
    if ($hash -ne $s.Sha) { throw "$($s.Name) SHA256 mismatch: got $hash expected $($s.Sha)" }
    Write-Log "$($s.Name): SHA256 verified" 'OK'
    New-Item -ItemType Directory -Path $s.Dest -Force | Out-Null
    if ($pkg.EndsWith('.zip')) {
        $seven = $tools.SevenZip
        & $seven x -y "-o$($s.Dest)" $pkg | Out-Null
    } else {
        $seven = $tools.SevenZip
        & $seven x -y -tnsis "-o$($s.Dest)" $pkg | Out-Null
    }
    if (-not (Test-Path $keyPath)) { throw "$($s.Name): extraction did not produce $keyPath" }
    Write-Log "$($s.Name): extracted OK" 'OK'
}

Write-Log 'All tools ready.' 'OK'
