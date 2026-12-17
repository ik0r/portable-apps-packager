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
.PARAMETER InstalledSource
  Path to a local copy of the app to build from instead of downloading. Reuses
  the same exe-finding logic as an extracted archive (exe at the root, in a
  single subdirectory, or at Config.ArchiveRoot). No fixed local directory.
  For permanently git-tracked sources use Config.LocalSourceDir instead.
.PARAMETER NoUpdateCheck
  Use InstalledVersion from config instead of querying upstream for the latest.
.PARAMETER DryRun
  Only resolve versions and report, do not build.
#>
param(
    [Parameter(Mandatory = $true)][string]$App,
    [switch]$Force,
    [string]$InstalledSource,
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
        $release = Get-GitHubLatestRelease -Owner $vs.Owner -Repo $vs.Repo -TagPrefix $vs.TagPrefix
        $version = Get-SemVer $release.tag_name
        $asset = $release.assets | Where-Object { $_.name -like ($vs.AssetPattern -replace '\{version\}', $version) } | Select-Object -First 1
        if (-not $asset) { throw "Asset not found in $($vs.Owner)/$($vs.Repo) release $($release.tag_name) matching $($vs.AssetPattern)" }
        return @{ Version = $version; Url = $asset.browser_download_url; AssetName = $asset.name; ReleaseDate = $release.published_at; Hash = $null }
    }
    if ($vs.Type -eq 'UrlYaml') {
        $url = $vs.VersionUrl
        Write-Log "Fetching version from $url"
        $text = Invoke-WebText -Uri $url
        $m = [regex]::Match($text, $vs.VersionRegex)
        if (-not $m.Success) { throw "Cannot match version regex in $url" }
        $version = Get-SemVer $m.Groups[1].Value
        $dl = $vs.DownloadUrlTemplate -replace '\{version\}', $version
        $hash = $null
        $hm = [regex]::Match($text, 'sha512:\s*([A-Za-z0-9+/=]+)')
        if ($hm.Success) { $hash = $hm.Groups[1].Value }
        return @{ Version = $version; Url = $dl; AssetName = [System.IO.Path]::GetFileName($dl); ReleaseDate = $null; Hash = $hash; Fallback = ($vs.FallbackUrlTemplate -replace '\{version\}', $version) }
    }
    if ($vs.Type -eq 'UrlHtml') {
        # Generic HTML page: regex-extract the version, then build the download URL
        # either from a template with {version} or by a second regex on the same page.
        $url = $vs.VersionUrl
        Write-Log "Fetching version from $url"
        $text = Invoke-WebText -Uri $url
        $m = [regex]::Match($text, $vs.VersionRegex)
        if (-not $m.Success) { throw "Cannot match version regex in $url" }
        $version = Get-SemVer $m.Groups[1].Value
        if ($vs.DownloadUrlRegex) {
            $dm = [regex]::Match($text, $vs.DownloadUrlRegex)
            if (-not $dm.Success) { throw "Cannot match download URL regex in $url" }
            $dl = $dm.Groups[1].Value
            # allow {version} placeholder inside a captured URL
            $dl = $dl -replace '\{version\}', $version
        } elseif ($vs.DownloadUrlTemplate) {
            $dl = $vs.DownloadUrlTemplate -replace '\{version\}', $version
        } else {
            throw "UrlHtml for $($Config.Id) needs DownloadUrlRegex or DownloadUrlTemplate"
        }
        if ($dl -match '^/') { $dl = ([uri]$url).GetLeftPart([uri]::Partial) + $dl }
        return @{ Version = $version; Url = $dl; AssetName = [System.IO.Path]::GetFileName($dl); ReleaseDate = $null; Hash = $null; Fallback = $null }
    }
    if ($vs.Type -eq 'Manual') {
        # Upstream is frozen: the version is authoritative in config and the
        # binary lives in the repo (LocalSourceDir), so no network lookup.
        if (-not $Config.InstalledVersion) { throw "Manual VersionSource needs InstalledVersion" }
        return @{ Version = $Config.InstalledVersion; Url = $Config.CurrentDownloadUrl; AssetName = $null; ReleaseDate = $null; Hash = $null; Fallback = $null }
    }
    throw "Unknown VersionSource.Type: $($vs.Type)"
}

# Locate the main exe inside a directory. Supports a wildcard pattern
# (MainExePattern) for apps whose exe filename embeds the version number.
function Find-MainExe {
    param([string]$Dir, [object]$Config)
    $pattern = if ($Config.MainExePattern) { $Config.MainExePattern } else { $Config.MainExe }
    $hit = Get-ChildItem -LiteralPath $Dir -Filter $pattern -File -ErrorAction SilentlyContinue | Select-Object -First 1
    return $hit
}

function Get-ArchiveRoot {
    param([string]$ExtractDir, [object]$Config, [string]$MainExe)
    if ($Config.ArchiveRoot -and $Config.ArchiveRoot -ne 'auto') {
        $p = Join-Path $ExtractDir $Config.ArchiveRoot
        if (Test-Path $p) { return $p }
    }
    # If exe is directly in extract dir, that's the root
    if (Find-MainExe -Dir $ExtractDir -Config $Config) { return $ExtractDir }
    # Otherwise look for a single subdirectory containing the exe
    $candidates = @(Get-ChildItem -Path $ExtractDir -Directory | Where-Object {
        Find-MainExe -Dir $_.FullName -Config $Config
    })
    if ($candidates.Count -eq 1) { return $candidates[0].FullName }
    if ($candidates.Count -gt 1) {
        Write-Log "Multiple candidate roots found, choosing first: $($candidates[0].FullName)" 'WARN'
        return $candidates[0].FullName
    }
    throw "Could not locate main exe ($MainExe) inside extracted archive at $ExtractDir"
}

# Download extra files (e.g. official language packs) and place them into the
# staged App dir. Unlike resources\, these come from a URL at build time instead
# of being checked into the repo. Optional Sha256 makes the download immutable;
# optional CacheByVersion prefixes the cache filename with the app version for
# fixed URLs whose content is updated in place.
function Copy-BundledFiles {
    param([object]$Config, [string]$Version, [string]$TargetAppDir, [object]$Tools)
    if (-not $Config.BundledFiles) { return }
    foreach ($bf in $Config.BundledFiles) {
        $url = [string]$bf.Url
        $destRel = [string]$bf.Destination
        if (-not $url -or -not $destRel) { throw "BundledFiles entry needs Url and Destination" }
        $leaf = Split-Path $url -Leaf
        $cacheName = if ($bf.CacheByVersion) { "$Version-$leaf" } else { $leaf }
        $cachePath = Join-Path $Tools.DownloadsDir $cacheName
        if ($bf.Sha256) {
            Get-VerifiedDownload -Url $url -Destination $cachePath -Sha256 $bf.Sha256 | Out-Null
        } else {
            Invoke-Download -Url $url -Destination $cachePath | Out-Null
        }
        $dst = Join-Path $TargetAppDir $destRel
        $parent = Split-Path $dst -Parent
        if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
        Copy-Item -LiteralPath $cachePath -Destination $dst -Force
        Write-Log "Bundled $destRel from $url"
    }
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
    if ($Config.RunAsAdmin) {
        # force = quit if elevation is denied; try = continue with reduced features.
        # compile-force sets the NSIS manifest instead of self-elevating; only
        # needed when environment variables break under force.
        $valid = @('force', 'try', 'compile-force')
        if ($valid -notcontains $Config.RunAsAdmin) {
            throw "RunAsAdmin must be one of: $($valid -join ', ')"
        }
        [void]$sb.AppendLine("RunAsAdmin=$($Config.RunAsAdmin)")
    }
    if ($Config.CommandLineArguments) {
        [void]$sb.AppendLine("CommandLineArguments=$($Config.CommandLineArguments)")
    }
    if ($Config.WorkingDirectory) {
        [void]$sb.AppendLine("WorkingDirectory=$($Config.WorkingDirectory)")
    }
    [void]$sb.AppendLine()
    [void]$sb.AppendLine('[Activate]')
    [void]$sb.AppendLine('Registry=false')
    [void]$sb.AppendLine()
    [void]$sb.AppendLine('[DirectoriesMove]')
    foreach ($d in $Config.DataDirectories) {
        # Each entry is either a plain string (Data key == app dir name) or an object
        # {Name, Target} when the two must differ. The latter is required when the app's
        # own data folder is named "settings" -- a reserved Data key in the launcher
        # (DirectoriesMove.nsh pops "You can't [DirectoriesMove] settings" on that key).
        # Key = folder name inside PAF Data\; value = where the app expects it while running.
        $dataKey = if ($d -is [string]) { $d } else { $d.Name }
        $appTarget = if ($d -is [string]) { $d } else { $d.Target }
        [void]$sb.AppendLine("$dataKey=%PAL:AppDir%\$appdir\$appTarget")
    }
    # External data dirs live outside the app folder while running (e.g. %APPDATA%).
    # Left side is the folder name in PAF Data\, right side is the runtime target.
    if ($Config.ExternalDataDirectories) {
        foreach ($e in $Config.ExternalDataDirectories) {
            [void]$sb.AppendLine("$($e.Name)=$($e.Target)")
        }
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
        # Preserve path is the app-side runtime folder (Target for {Name,Target} entries).
        $appTarget = if ($d -is [string]) { $d } else { $d.Target }
        [void]$sb.AppendLine("PreserveDirectory$i=App\$appdir\$appTarget")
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
$appDirs = Get-AppDirs -Name $App

foreach ($appDir in $appDirs) {
    $appName = $appDir.Name
    Write-Log "===== Building $appName ====="
    $Config = Read-AppConfig -AppDir $appDir.FullName
    $id = $Config.Id
    $ctx = @{ Name = $appName; Config = $Config; AppDir = $appDir.FullName; Tools = $tools }

    if ($NoUpdateCheck) {
        $version = $Config.InstalledVersion
        $url = $Config.CurrentDownloadUrl
        $info = @{ Fallback = $null }
        Write-Log "Using configured version $version (no update check)"
    } else {
        $info = Resolve-LatestVersion -Config $Config
        $version = $info.Version
        $url = $info.Url
        Write-Log "Latest version: $version  URL: $url"
        Write-Log "Installed version: $($Config.InstalledVersion)"
    }
    $ctx.Version = $version
    $ctx.Url = $url
    $ctx.Fallback = $info.Fallback
    # pre-build hook runs before any download/staging; may override Version/Url/Fallback.
    Invoke-AppHook -AppDir $appDir.FullName -HookName 'pre-build' -Context $ctx
    $version = $ctx.Version
    $url = $ctx.Url
    $info = @{ Fallback = $ctx.Fallback }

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
    $ctx.StageRoot = $stageRoot
    $ctx.PafDir = $pafDir
    New-Item -ItemType Directory -Path $pafDir -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $pafDir 'App\AppInfo\Launcher') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $pafDir 'Data') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $pafDir 'Other') -Force | Out-Null

    # obtain app files
    if ($InstalledSource) {
        if (-not (Test-Path -LiteralPath $InstalledSource -PathType Container)) {
            throw "InstalledSource not found: $InstalledSource"
        }
        $appRoot = Get-ArchiveRoot -ExtractDir $InstalledSource -Config $Config -MainExe $Config.MainExe
        Write-Log "Using local copy: $appRoot"
    } elseif ($Config.LocalSourceDir) {
        # Frozen upstream: files are checked into apps\<name>\<LocalSourceDir>\.
        # No download, no extraction, no dependence on a live upstream URL.
        $appRoot = Join-Path $appDir.FullName $Config.LocalSourceDir
        if (-not (Test-Path -LiteralPath $appRoot -PathType Container)) {
            throw "LocalSourceDir not found: $appRoot"
        }
        Write-Log "Using git-tracked source files: $appRoot"
    } else {
        $archiveName = Split-Path $url -Leaf
        # Some publishers serve a fixed URL whose content changes in place on
        # upgrade (e.g. Core Temp's CoreTemp64.zip). Cache such downloads under
        # a version-qualified name so a new version never reuses stale bytes.
        if ($Config.CacheDownloadByVersion) {
            $archiveName = "$version-$archiveName"
        }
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
        if ($Config.SingleFileExe) {
            # Some apps (e.g. Bitwarden Desktop) ship a single self-contained
            # portable EXE rather than an extractable archive. Stage it in a
            # plain directory under the stable MainExe name so the rest of the
            # pipeline (robocopy, launcher, installer) works unchanged.
            $extractDir = Join-Path $stageRoot '_single'
            New-Item -ItemType Directory -Path $extractDir -Force | Out-Null
            Copy-Item -LiteralPath $dl -Destination (Join-Path $extractDir $Config.MainExe) -Force
            $appRoot = $extractDir
        } else {
            $extractDir = Join-Path $stageRoot '_extract'
            Expand-Archive7z -Archive $dl -Destination $extractDir
            $appRoot = Get-ArchiveRoot -ExtractDir $extractDir -Config $Config -MainExe $Config.MainExe
        }
    }

    # copy app files into PAF App/<AppDirName> using robocopy (handles long paths/locked caches)
    $targetAppDir = Join-Path $pafDir "App\$($Config.AppDirName)"
    New-Item -ItemType Directory -Path $targetAppDir -Force | Out-Null
    Write-Log "Copying app files to $targetAppDir"
    $rcArgs = @($appRoot, $targetAppDir, '/E', '/R:0', '/W:0', '/NFL', '/NDL', '/NJH', '/NJS', '/NP')
    # Exclude runtime data directories - they belong in PAF Data, not in App,
    # and when building from an installed copy we must not bundle personal data.
    $xdDirs = @()
    foreach ($d in $Config.DataDirectories) {
        # Exclude the app-side folder (Target for {Name,Target} entries) from App\.
        $appTarget = if ($d -is [string]) { $d } else { $d.Target }
        $xdDirs += "/XD"; $xdDirs += (Join-Path $appRoot $appTarget)
    }
    # Config-specific path exclusions (relative to appRoot). Used for deeply nested
    # read-only resource dirs whose full paths exceed what NSIS's File command can open.
    if ($Config.ExcludePaths) {
        foreach ($p in $Config.ExcludePaths) { $xdDirs += "/XD"; $xdDirs += (Join-Path $appRoot $p) }
    }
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
    # Some apps (MobaXterm, WinBox) embed the version in their exe filename. Normalize
    # it to a stable name so the launcher's ProgramExecutable never changes across updates.
    if ($Config.LauncherExe) {
        $found = Find-MainExe -Dir $targetAppDir -Config $Config
        if (-not $found) { throw "LauncherExe requested but no exe matched '$($Config.MainExePattern)' in $targetAppDir" }
        $stable = Join-Path $targetAppDir $Config.LauncherExe
        if ($found.Name -ne $Config.LauncherExe) {
            Rename-Item -LiteralPath $found.FullName -NewName $Config.LauncherExe -Force
            Write-Log "Renamed main exe '$($found.Name)' -> '$($Config.LauncherExe)'"
        }
        # launcher should point to the stable name
        $Config.MainExe = $Config.LauncherExe
    }
    # Ensure empty data directory stubs exist in PAF Data\ (the launcher's DirectoriesMove needs the key names).
    # For {Name,Target} entries the stub uses Name (the Data key), not the app-side Target.
    foreach ($d in $Config.DataDirectories) {
        $dataKey = if ($d -is [string]) { $d } else { $d.Name }
        $dataStub = Join-Path $pafDir "Data\$dataKey"
        if (-not (Test-Path $dataStub)) { New-Item -ItemType Directory -Path $dataStub -Force | Out-Null }
    }
    # SeedDataFiles: copy selected default files from the upstream app root into
    # PAF App\DefaultData\. The launcher (Segments\Settings.nsh) copies
    # App\DefaultData\*.* into Data\ on the first run, when Data\settings does not
    # exist yet. This is the ONLY place default data reaches the installed package:
    # the standard PortableApps.com Installer (non-plugin build) packs App\*, Other\*
    # and the root exe/html, but NEVER Data\ (File /r ..\..\Data only exists in the
    # plugin-installer branch), so writing seeds to Data\ at build time is a no-op.
    # Use for apps that need a marker/default config present in Data\ on first run
    # (e.g. Deskflow's settings\Deskflow.conf). Paths are relative to appRoot and to
    # App\DefaultData\ (which mirrors the Data\ layout).
    if ($Config.SeedDataFiles) {
        foreach ($sd in $Config.SeedDataFiles) {
            # Plain string: source path relative to appRoot, and the same path under DefaultData\.
            # {From, To}: From is relative to appRoot; To is relative to App\DefaultData\ (use when
            # the Data key differs from the app folder, e.g. the reserved "settings" name).
            $srcRel = if ($sd -is [string]) { $sd } else { $sd.From }
            $dstRel = if ($sd -is [string]) { $sd } else { $sd.To }
            $srcFile = Join-Path $appRoot $srcRel
            $dstFile = Join-Path $pafDir "App\DefaultData\$dstRel"
            $dstParent = Split-Path $dstFile -Parent
            if ($dstParent -and -not (Test-Path $dstParent)) { New-Item -ItemType Directory -Path $dstParent -Force | Out-Null }
            if (Test-Path -LiteralPath $srcFile) {
                Copy-Item -LiteralPath $srcFile -Destination $dstFile -Force
                Write-Log "Seeded App\DefaultData\$dstRel from upstream: $srcRel"
            } else {
                Write-Log "SeedDataFiles entry '$srcRel' not found in upstream app root" 'WARN'
            }
        }
    }
    # External data dirs (e.g. %APPDATA%) also need a Data\ stub to move in/out.
    if ($Config.ExternalDataDirectories) {
        foreach ($e in $Config.ExternalDataDirectories) {
            $dataStub = Join-Path $pafDir "Data\$($e.Name)"
            if (-not (Test-Path $dataStub)) { New-Item -ItemType Directory -Path $dataStub -Force | Out-Null }
        }
    }
    # DataFiles need an initial copy in Data\ as the FilesMove source. Copy the
    # shipped default from App\ (if present) so first run has sensible defaults.
    if ($Config.DataFiles -and $Config.DataFiles.Count -gt 0) {
        foreach ($f in $Config.DataFiles) {
            $srcFile = Join-Path $targetAppDir $f
            $dstFile = Join-Path $pafDir "Data\$f"
            $dstParent = Split-Path $dstFile -Parent
            if ($dstParent -and -not (Test-Path $dstParent)) { New-Item -ItemType Directory -Path $dstParent -Force | Out-Null }
            if (Test-Path $srcFile) {
                Copy-Item $srcFile $dstFile -Force
                Write-Log "Seeded Data\ file from App: $f"
            } else {
                Write-Log "DataFiles entry '$f' not found in App\; FilesMove source will be missing" 'WARN'
            }
        }
    }

    # Per-app bundled resources (apps\<name>\resources\) are copied verbatim into
    # the PAF App dir after the upstream files. Useful for patches/config overrides.
    $resDir = Join-Path $appDir.FullName 'resources'
    if (Test-Path -LiteralPath $resDir) {
        # Exclude .gitkeep placeholders (directory markers for git).
        $resFiles = @(Get-ChildItem -LiteralPath $resDir -Recurse -File | Where-Object { $_.Name -ne '.gitkeep' })
        if ($resFiles.Count -gt 0) {
            Write-Log "Copying $($resFiles.Count) app resource file(s) into App dir"
            & robocopy.exe $resDir $targetAppDir '/E' '/R:0' '/W:0' '/NFL' '/NDL' '/NJH' '/NJS' '/NP' '/XF' '.gitkeep' | Out-Null
            if ($LASTEXITCODE -ge 8) { throw "robocopy resources failed with exit $LASTEXITCODE" }
        }
    }
    # BundledFiles: fetch official extra files from the network into App\.
    # Runs after resources\ so a configured URL always wins over a checked-in copy.
    Copy-BundledFiles -Config $Config -Version $version -TargetAppDir $targetAppDir -Tools $tools

    # pre-package hook: app files are staged, metadata not yet written. Can patch
    # files or tweak $Context.Config (a PSCustomObject is a reference type, so edits
    # here are visible to the metadata generators below).
    Invoke-AppHook -AppDir $appDir.FullName -HookName 'pre-package' -Context $ctx

    # write metadata
    Write-Utf8NoBom (Join-Path $pafDir 'App\AppInfo\appinfo.ini') (New-AppInfoIni -Config $Config -Version $version)
    Write-Utf8NoBom (Join-Path $pafDir "App\AppInfo\Launcher\$id.ini") (New-LauncherIni -Config $Config)
    Write-Utf8NoBom (Join-Path $pafDir 'App\AppInfo\installer.ini') (New-InstallerIni -Config $Config)

    # icons: prefer apps\<name>\icons, fall back to the official template
    $dstIcons = Join-Path $pafDir 'App\AppInfo'
    $customIcons = Join-Path $appDir.FullName 'icons'
    if ((Test-Path -LiteralPath $customIcons) -and (Get-ChildItem -Path $customIcons -Filter 'appicon*' -File)) {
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
    $pafFile = Build-Installer -PafDir $pafDir -Config $Config -Version $version
    $ctx.PafFile = $pafFile

    # post-package hook: final .paf.exe produced; good place for signing, copying
    # elsewhere, or notifying. Runs once per app after a successful build.
    Invoke-AppHook -AppDir $appDir.FullName -HookName 'post-package' -Context $ctx

    Write-Log "DONE: $id $version" 'OK'
}
