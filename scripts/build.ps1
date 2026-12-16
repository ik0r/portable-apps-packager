<#
.SYNOPSIS
  Build a PortableApps.com Format .paf.exe from an app config.
.DESCRIPTION
  Fully automated: resolve latest version -> download -> verify -> assemble PAF tree
  -> generate launcher (headless makensis) -> generate installer (headless makensis).
.PARAMETER App
  App config filename (without .json) in apps\, or 'all'.
.PARAMETER Force
  Rebuild even if output for this version already exists.
.PARAMETER UseInstalled
  Build from the copy of the app already in ThirdPartyApps (no download).
.PARAMETER NoUpdateCheck
  Use InstalledVersion from config instead of querying upstream for the latest.
.PARAMETER DryRun
  Only resolve versions and report, do not build.
#>
param(
    [Parameter(Mandatory = $true)][string]$App,
    [switch]$Force,
    [switch]$UseInstalled,
    [switch]$NoUpdateCheck,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

$tools = Get-ToolPaths
New-Item -ItemType Directory -Path $tools.LogsDir -Force | Out-Null
$script:LogFile = Join-Path $tools.LogsDir ('build-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.log')

function Resolve-LatestVersion {
    param([object]$Config)
    $vs = $Config.VersionSource
    if ($vs.Type -eq 'GitHub') {
        $release = Get-GitHubLatestRelease -Owner $vs.Owner -Repo $vs.Repo
        $version = Get-SemVer $release.tag_name
        $asset = $release.assets | Where-Object { $_.name -like ($vs.AssetPattern -replace '\{version\}', $version) } | Select-Object -First 1
        if (-not $asset) { throw "Asset not found in $($vs.Owner)/$($vs.Repo) release $($release.tag_name) matching $($vs.AssetPattern)" }
        return @{ Version = $version; Url = $asset.browser_download_url; AssetName = $asset.name; ReleaseDate = $release.published_at; Hash = $null }
    }
    if ($vs.Type -eq 'UrlYaml') {
        $url = $vs.VersionUrl
        Write-Log "Fetching version from $url"
        $resp = Invoke-WebRequest -Uri $url -TimeoutSec 60 -UseBasicParsing
        $text = if ($resp.Content -is [byte[]]) { [System.Text.Encoding]::UTF8.GetString($resp.Content) } else { [string]$resp.Content }
        $m = [regex]::Match($text, $vs.VersionRegex)
        if (-not $m.Success) { throw "Cannot match version regex in $url" }
        $version = Get-SemVer $m.Groups[1].Value
        $dl = $vs.DownloadUrlTemplate -replace '\{version\}', $version
        $hash = $null
        $hm = [regex]::Match($text, 'sha512:\s*([A-Za-z0-9+/=]+)')
        if ($hm.Success) { $hash = $hm.Groups[1].Value }
        return @{ Version = $version; Url = $dl; AssetName = [System.IO.Path]::GetFileName($dl); ReleaseDate = $null; Hash = $hash; Fallback = ($vs.FallbackUrlTemplate -replace '\{version\}', $version) }
    }
    throw "Unknown VersionSource.Type: $($vs.Type)"
}

function Get-ArchiveRoot {
    param([string]$ExtractDir, [object]$Config, [string]$MainExe)
    if ($Config.ArchiveRoot -and $Config.ArchiveRoot -ne 'auto') {
        $p = Join-Path $ExtractDir $Config.ArchiveRoot
        if (Test-Path $p) { return $p }
    }
    # If exe is directly in extract dir, that's the root
    if (Test-Path (Join-Path $ExtractDir $MainExe)) { return $ExtractDir }
    # Otherwise look for a single subdirectory containing the exe
    $candidates = Get-ChildItem -Path $ExtractDir -Directory | Where-Object {
        Test-Path (Join-Path $_.FullName $MainExe)
    }
    if ($candidates.Count -eq 1) { return $candidates[0].FullName }
    if ($candidates.Count -gt 1) {
        Write-Log "Multiple candidate roots found, choosing first: $($candidates[0].FullName)" 'WARN'
        return $candidates[0].FullName
    }
    throw "Could not locate $MainExe inside extracted archive at $ExtractDir"
}

function New-AppInfoIni {
    param([object]$Config, [string]$Version)
    $pv = if ($Config.PackageVersionOverride) { $Config.PackageVersionOverride } else { ConvertTo-PackageVersion $Version }
    $lic = $Config.License
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('[Format]')
    [void]$sb.AppendLine('Type=PortableAppsFormat')
    [void]$sb.AppendLine('Version=3.9')
    [void]$sb.AppendLine()
    [void]$sb.AppendLine('[Details]')
    [void]$sb.AppendLine("Name=$($Config.Name)")
    [void]$sb.AppendLine("AppId=$($Config.Id)")
    [void]$sb.AppendLine("Publisher=$($Config.Publisher) & PortableApps.com")
    [void]$sb.AppendLine("Homepage=$($Config.Homepage)")
    [void]$sb.AppendLine("Category=$($Config.Category)")
    [void]$sb.AppendLine("Description=$($Config.Description)")
    [void]$sb.AppendLine("Language=$($Config.Language)")
    [void]$sb.AppendLine()
    [void]$sb.AppendLine('[License]')
    [void]$sb.AppendLine("Shareable=$($lic.Shareable)")
    [void]$sb.AppendLine("OpenSource=$($lic.OpenSource)")
    [void]$sb.AppendLine("Freeware=$($lic.Freeware)")
    [void]$sb.AppendLine("CommercialUse=$($lic.CommercialUse)")
    [void]$sb.AppendLine()
    [void]$sb.AppendLine('[Version]')
    [void]$sb.AppendLine("PackageVersion=$pv")
    [void]$sb.AppendLine("DisplayVersion=$Version")
    [void]$sb.AppendLine()
    [void]$sb.AppendLine('[Control]')
    [void]$sb.AppendLine('Icons=1')
    [void]$sb.AppendLine("Start=$($Config.Id).exe")
    return $sb.ToString()
}

function New-LauncherIni {
    param([object]$Config)
    $appdir = $Config.AppDirName
    $exe = $Config.MainExe
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('[Launch]')
    [void]$sb.AppendLine("ProgramExecutable=$appdir\$exe")
    [void]$sb.AppendLine('DirectoryMoveOK=yes')
    [void]$sb.AppendLine('SupportsUNC=yes')
    [void]$sb.AppendLine()
    [void]$sb.AppendLine('[Activate]')
    [void]$sb.AppendLine('Registry=false')
    [void]$sb.AppendLine()
    [void]$sb.AppendLine('[DirectoriesMove]')
    foreach ($d in $Config.DataDirectories) {
        # Key = folder name inside PAF Data\; value = where the app expects it while running.
        [void]$sb.AppendLine("$d=%PAL:AppDir%\$appdir\$d")
    }
    if ($Config.DataFiles -and $Config.DataFiles.Count -gt 0) {
        [void]$sb.AppendLine()
        [void]$sb.AppendLine('[FilesMove]')
        foreach ($f in $Config.DataFiles) {
            [void]$sb.AppendLine("$f=%PAL:AppDir%\$appdir")
        }
    }
    return $sb.ToString()
}

function New-InstallerIni {
    param([object]$Config)
    $appdir = $Config.AppDirName
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('[DirectoriesToPreserve]')
    $i = 1
    foreach ($d in $Config.DataDirectories) {
        [void]$sb.AppendLine("PreserveDirectory$i=App\$appdir\$d")
        $i++
    }
    if ($Config.DataFiles -and $Config.DataFiles.Count -gt 0) {
        [void]$sb.AppendLine()
        [void]$sb.AppendLine('[FilesToPreserve]')
        $i = 1
        foreach ($f in $Config.DataFiles) {
            [void]$sb.AppendLine("PreserveFile$i=App\$appdir\$f")
            $i++
        }
    }
    return $sb.ToString()
}

function Build-Launcher {
    param([string]$PafDir, [object]$Config, [string]$Version)
    $makensis = Join-Path $tools.LauncherTool 'App\NSIS\makensis.exe'
    $nsi = 'Other\Source\PortableApps.comLauncher.nsi'
    $name = $Config.Name
    $id = $Config.Id
    $pv = if ($Config.PackageVersionOverride) { $Config.PackageVersionOverride } else { ConvertTo-PackageVersion $Version }

    Write-Log "Building launcher for $id..."
    $old = Get-Location
    try {
        Set-Location $tools.LauncherTool
        $logPath = Join-Path $tools.LogsDir "launcher-$id.log"
        $args = @("/O$logPath", "/DPACKAGE=$PafDir", "/DNamePortable=$name", "/DAppID=$id", "/DVersion=$pv", $nsi)
        & $makensis @args 2>&1 | ForEach-Object { Write-Log $_ 'INFO' }
        if ($LASTEXITCODE -ne 0) { throw "makensis launcher build failed (exit $LASTEXITCODE). See $logPath" }
    } finally {
        Set-Location $old
    }
    $launcher = Join-Path $PafDir "$id.exe"
    if (-not (Test-Path $launcher)) { throw "Launcher not produced at $launcher" }
    Write-Log "Launcher created: $launcher ($((Get-Item $launcher).Length) bytes)" 'OK'
}

function Build-Installer {
    param([string]$PafDir, [object]$Config, [string]$Version)
    $installerSrc = Join-Path $tools.InstallerTool 'App\installer'
    $bits = Join-Path $tools.InstallerTool 'App\default_bits'
    $nsisRoot = Join-Path $tools.InstallerTool 'App\nsis'
    $makensis = Join-Path $nsisRoot 'makensis.exe'
    $sourceDir = Join-Path $PafDir 'Other\Source'
    New-Item -ItemType Directory -Path $sourceDir -Force | Out-Null

    Write-Log "Staging installer sources..."
    Copy-Item -Path (Join-Path $installerSrc '*') -Destination $sourceDir -Recurse -Force
    Copy-Item -Path (Join-Path $bits '*.bmp') -Destination $sourceDir -Force

    $id = $Config.Id
    $name = $Config.Name
    $pv = if ($Config.PackageVersionOverride) { $Config.PackageVersionOverride } else { ConvertTo-PackageVersion $Version }
    $filename = "${id}_$Version"
    $langs = $Config.Language
    $cfg = New-Object System.Text.StringBuilder
    [void]$cfg.AppendLine("!define PORTABLEAPPNAME `"$name`"")
    [void]$cfg.AppendLine("!define PORTABLEAPPNAMEDOUBLEDAMPERSANDS `"$name`"")
    [void]$cfg.AppendLine("!define APPID `"$id`"")
    [void]$cfg.AppendLine("!define VERSION `"$pv`"")
    [void]$cfg.AppendLine("!define FILENAME `"$filename`"")
    [void]$cfg.AppendLine('!define INSTALLERCOMMENTS ""')
    [void]$cfg.AppendLine('!define INSTALLERADDITIONALTRADEMARKS ""')
    if ($langs -eq 'Multilingual') {
        [void]$cfg.AppendLine('!define INSTALLERMULTILINGUAL')
        [void]$cfg.AppendLine('!define USES_ENGLISH')
        [void]$cfg.AppendLine('!define USES_ENGLISHGB')
        [void]$cfg.AppendLine('!define USES_SIMPCHINESE')
        [void]$cfg.AppendLine('!define USES_TRADCHINESE')
    } else {
        $langMap = @{ 'English'='English'; 'SimpChinese'='SimpChinese'; 'TradChinese'='TradChinese' }
        $l = if ($langMap.ContainsKey($langs)) { $langMap[$langs] } else { 'English' }
        [void]$cfg.AppendLine("!define INSTALLERLANGUAGE `"$l`"")
    }
    Write-Utf16LeBom (Join-Path $sourceDir 'PortableApps.comInstallerConfig.nsh') $cfg.ToString()

    Write-Log "Compiling .paf.exe..."
    $old = Get-Location
    try {
        Set-Location $sourceDir
        $logPath = Join-Path $tools.LogsDir "installer-$id.log"
        $args = @("/O$logPath", "/DNSISDIR=$nsisRoot", 'PortableApps.comInstaller.nsi')
        & $makensis @args 2>&1 | ForEach-Object { Write-Log $_ 'INFO' }
        if ($LASTEXITCODE -ne 0) { throw "makensis installer build failed (exit $LASTEXITCODE). See $logPath" }
    } finally {
        Set-Location $old
    }
    # NSIS OutFile is "..\..\..\<filename>.paf.exe" relative to <PAF>\Other\Source,
    # which resolves to the parent of the PAF folder (the per-build staging root).
    $paf = Join-Path (Split-Path $PafDir -Parent) "$filename.paf.exe"
    if (-not (Test-Path $paf)) { throw "Installer not produced at $paf" }
    New-Item -ItemType Directory -Path $tools.OutputDir -Force | Out-Null
    $dest = Join-Path $tools.OutputDir "$filename.paf.exe"
    Move-Item $paf $dest -Force
    $h = Get-FileHashSHA256 $dest
    Write-Log "PAF created: $dest" 'OK'
    Write-Log "PAF SHA256: $h" 'OK'
    return $dest
}

# ---- main ----
$configs = if ($App -ieq 'all') { Get-ChildItem (Join-Path $tools.AppsDir '*.json') | Where-Object { $_.BaseName -notlike '_*' } } else { @(Get-Item (Join-Path $tools.AppsDir "$App.json")) }

foreach ($cfgFile in $configs) {
    Write-Log "===== Building $($cfgFile.BaseName) ====="
    $Config = Get-Content $cfgFile.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
    $id = $Config.Id

    if ($NoUpdateCheck) {
        $version = $Config.InstalledVersion
        $url = $Config.CurrentDownloadUrl
        Write-Log "Using configured version $version (no update check)"
    } else {
        $info = Resolve-LatestVersion -Config $Config
        $version = $info.Version
        $url = $info.Url
        Write-Log "Latest version: $version  URL: $url"
        Write-Log "Installed version: $($Config.InstalledVersion)"
    }

    $filename = "${id}_$version.paf.exe"
    $outPath = Join-Path $tools.OutputDir $filename
    if ((Test-Path $outPath) -and -not $Force) {
        Write-Log "Output already exists, skipping (use -Force to rebuild): $outPath" 'WARN'
        continue
    }
    if ($DryRun) {
        Write-Log "[DryRun] Would build $filename from $url"
        continue
    }

    # staging (unique per build to avoid destructive deletes; old stages can be cleaned manually)
    $buildTag = Get-Date -Format 'yyyyMMdd-HHmmss'
    $stageRoot = Join-Path $tools.StagingDir "${id}_$buildTag"
    $pafDir = Join-Path $stageRoot $id
    New-Item -ItemType Directory -Path $pafDir -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $pafDir 'App\AppInfo\Launcher') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $pafDir 'Data') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $pafDir 'Other') -Force | Out-Null

    # obtain app files
    if ($UseInstalled) {
        $src = "S:\PortableApps\ThirdPartyApps\$($Config.AppDirName)-$($Config.InstalledVersion)-win-x64"
        if (-not (Test-Path $src)) {
            # Try to locate by exe name
            $src = (Get-ChildItem 'S:\PortableApps\ThirdPartyApps' -Directory | Where-Object { Test-Path (Join-Path $_.FullName $Config.MainExe) } | Select-Object -First 1).FullName
        }
        if (-not $src) { throw "Could not locate installed copy for $id" }
        Write-Log "Using installed copy: $src"
        $appRoot = $src
    } else {
        $archiveName = Split-Path $url -Leaf
        $dl = Join-Path $tools.DownloadsDir $archiveName
        try {
            Invoke-Download -Url $url -Destination $dl | Out-Null
        } catch {
            if ($info.Fallback) {
                Write-Log "Primary download failed, trying fallback: $($info.Fallback)" 'WARN'
                Invoke-Download -Url $info.Fallback -Destination $dl | Out-Null
            } else { throw }
        }
        Write-Log "Verifying SHA256: $dl"
        Write-Log ("SHA256 = " + (Get-FileHashSHA256 $dl))
        $extractDir = Join-Path $stageRoot '_extract'
        Expand-Archive7z -Archive $dl -Destination $extractDir
        $appRoot = Get-ArchiveRoot -ExtractDir $extractDir -Config $Config -MainExe $Config.MainExe
    }

    # copy app files into PAF App/<AppDirName> using robocopy (handles long paths/locked caches)
    $targetAppDir = Join-Path $pafDir "App\$($Config.AppDirName)"
    New-Item -ItemType Directory -Path $targetAppDir -Force | Out-Null
    Write-Log "Copying app files to $targetAppDir"
    $rcArgs = @($appRoot, $targetAppDir, '/E', '/R:0', '/W:0', '/NFL', '/NDL', '/NJH', '/NJS', '/NP')
    # Exclude runtime data directories - they belong in PAF Data, not in App,
    # and when building from an installed copy we must not bundle personal data.
    $xdDirs = @()
    foreach ($d in $Config.DataDirectories) { $xdDirs += "/XD"; $xdDirs += (Join-Path $appRoot $d) }
    # Exclude native build artifacts (obj/, *.tlog) that create over-long paths
    # and break NSIS. They are not needed at runtime.
    $xdDirs += @('/XD', 'obj', '/XF', '*.tlog', '*.nativecodeanalysis.xml', '*.lastbuildstate')
    $rcArgs += $xdDirs
    & robocopy.exe @rcArgs | Out-Null
    if ($LASTEXITCODE -ge 8) { throw "robocopy failed with exit $LASTEXITCODE" }
    # Explicitly copy top-level hidden marker files (e.g. Termark's .portable) that robocopy may skip.
    Get-ChildItem -Path $appRoot -Force -File | Where-Object { $_.Name.StartsWith('.') } | ForEach-Object {
        Copy-Item -Path $_.FullName -Destination (Join-Path $targetAppDir $_.Name) -Force
    }
    # Ensure empty data directory stubs exist in PAF Data\ (the launcher's DirectoriesMove needs the key names).
    foreach ($d in $Config.DataDirectories) {
        $dataStub = Join-Path $pafDir "Data\$d"
        if (-not (Test-Path $dataStub)) { New-Item -ItemType Directory -Path $dataStub -Force | Out-Null }
    }

    # write metadata
    Write-Utf8NoBom (Join-Path $pafDir 'App\AppInfo\appinfo.ini') (New-AppInfoIni -Config $Config -Version $version)
    Write-Utf8NoBom (Join-Path $pafDir "App\AppInfo\Launcher\$id.ini") (New-LauncherIni -Config $Config)
    Write-Utf8NoBom (Join-Path $pafDir 'App\AppInfo\installer.ini') (New-InstallerIni -Config $Config)

    # icons: prefer apps\icons\<config name>, fall back to the official template
    $dstIcons = Join-Path $pafDir 'App\AppInfo'
    $customIcons = Join-Path $tools.AppsDir "icons\$($cfgFile.BaseName)"
    if (Test-Path -LiteralPath $customIcons) {
        $iconFiles = Get-ChildItem -Path $customIcons -Filter 'appicon*' -File
        Write-Log "Using custom icons from $customIcons"
    } else {
        $tplIcons = Join-Path $tools.TemplateDir 'App\AppInfo'
        $iconFiles = Get-ChildItem -Path $tplIcons -Filter 'appicon*' -File
        Write-Log "Custom icons not found; using template icons" 'WARN'
    }
    foreach ($icon in $iconFiles) {
        Copy-Item $icon.FullName (Join-Path $dstIcons $icon.Name) -Force
    }

    # help.html required by installer NSI
    Copy-Item (Join-Path $tools.TemplateDir 'help.html') (Join-Path $pafDir 'help.html') -Force

    Build-Launcher -PafDir $pafDir -Config $Config -Version $version
    Build-Installer -PafDir $pafDir -Config $Config -Version $version

    Write-Log "DONE: $id $version" 'OK'
}
