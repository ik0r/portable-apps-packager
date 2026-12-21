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
.PARAMETER PlanEntry
  JSON object {version,url,fallback,sha256,shaSource} already resolved by
  detect.ps1. When supplied, build skips all version/URL probing and uses these
  exact values, so the matrix leg builds precisely what detect decided.
.PARAMETER DryRun
  Only resolve versions and report, do not build.
.PARAMETER Verify
  After a successful build, run scripts\verify.ps1 against the produced
  installer; a failed self-check fails this build (non-zero exit).
.PARAMETER CleanStage
  Remove this build's staging tree on success (failures are kept for inspection).
  Off by default; clean.ps1 can also be run separately.
.PARAMETER NoPruneStale
  Keep older-version manifests/installers of the rebuilt app in output\ instead
  of removing them after a successful build. On by default (prune runs); GitHub
  Releases hold the historical versions.
#>
param(
    [Parameter(Mandatory = $true)][string]$App,
    [switch]$Force,
    [string]$InstalledSource,
    [switch]$NoUpdateCheck,
    [string]$PlanEntry,
    [switch]$DryRun,
    [switch]$Verify,
    [switch]$CleanStage,
    [switch]$NoPruneStale
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

if ($App -eq 'all' -and $InstalledSource) {
    throw "-InstalledSource cannot be combined with -App all: one local path cannot be used for every app"
}

$tools = Get-ToolPaths
New-Item -ItemType Directory -Path $tools.LogsDir -Force | Out-Null
$script:LogFile = Join-Path $tools.LogsDir ('build-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.log')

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
        Invoke-Download -Url $url -Destination $cachePath -Sha256 $bf.Sha256 -ShaSource 'bundled-pin' | Out-Null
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
    if ($Config.SplashTime) {
        [void]$sb.AppendLine("SplashTime=$($Config.SplashTime)")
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
        # Name = folder key inside PAF Data\; Target = where the app expects it at runtime.
        # Read-AppConfig normalizes shorthand strings to {Name, Target}. A distinct Name is
        # needed when the app folder is "settings" -- a reserved key in the launcher
        # (DirectoriesMove.nsh pops "You can't [DirectoriesMove] settings" on that key).
        [void]$sb.AppendLine("$($d.Name)=%PAL:AppDir%\$appdir\$($d.Target)")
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
        # Preserve path is the app-side runtime folder (Target).
        [void]$sb.AppendLine("PreserveDirectory$i=App\$appdir\$($d.Target)")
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

# ---- build stages -----------------------------------------------------------
# Each stage operates on a shared $ctx hashtable. Config (PSCustomObject) and ctx
# are reference types, so hook edits propagate to later stages exactly as before.

# Resolve version/url, build the context, run the pre-build hook (which may
# override version/url/fallback). Returns $null via $ctx.Skip when output exists.
function Initialize-BuildContext {
    param([object]$AppDir, [object]$Tools, [object]$Resolved, [switch]$NoUpdateCheck, [switch]$UseLocalSource, [switch]$Force, [switch]$DryRun)
    $appName = $AppDir.Name
    $Config = Read-AppConfig -AppDir $AppDir.FullName
    $ctx = @{ Name = $appName; Config = $Config; AppDir = $AppDir.FullName; Tools = $Tools; Skip = $false; HashManifestPath = $null }

    # A local source build must not query the network for a version it will
    # never download, otherwise an offline build silently fails on a dead link.
    if ($UseLocalSource) { $NoUpdateCheck = $true }

    # PlanEntry (CI matrix leg): consume the version/URL/hash detect.ps1 already
    # resolved. No network probe, no dependence on config's stale installed
    # version — the tag is deterministic and matches detect's decision.
    if ($Resolved) {
        $ctx.Version = [string]$Resolved.version
        $ctx.Url = [string]$Resolved.url
        $ctx.Fallback = [string]$Resolved.fallback
        $ctx.ExpectedSha256 = [string]$Resolved.sha256
        $ctx.ExpectedShaSource = if ($Resolved.shaSource) { [string]$Resolved.shaSource } else { 'none' }
        Write-Log "Using resolved plan entry: $($ctx.Version)  $($ctx.Url)"
    } elseif ($NoUpdateCheck) {
        $ctx.Version = $Config.InstalledVersion
        $ctx.Url = $Config.CurrentDownloadUrl
        $ctx.Fallback = $null
        $ctx.ExpectedSha256 = $Config.ExpectedSha256
        $ctx.ExpectedShaSource = if ($Config.ExpectedSha256) { 'config' } else { 'none' }
        # Manifest is a FALLBACK for Url/Hash, never an override of an explicit
        # config pin. Otherwise updating a stale pin would be silently undone.
        $manifestPath = Join-Path $Tools.OutputDir "$($Config.Id)_$($ctx.Version).paf.exe.manifest.json"
        if (Test-Path -LiteralPath $manifestPath) {
            $mf = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($mf.upstreamUrl) { $ctx.Url = $mf.upstreamUrl }
            if ($mf.upstreamSha256) {
                if ($Config.ExpectedSha256) {
                    if ($mf.upstreamSha256 -ne $Config.ExpectedSha256) {
                        Write-Log "Config ExpectedSha256 wins over manifest hash ($manifestPath)" 'WARN'
                    }
                } else {
                    $ctx.ExpectedSha256 = $mf.upstreamSha256
                    # Once the hash is read back from a manifest it is a historical
                    # baseline, regardless of the origin recorded when that manifest
                    # was built. Reporting it as a config pin tells users to edit a
                    # field that is empty; report it as a manifest anchor instead.
                    $ctx.ExpectedShaSource = 'manifest-sidecar'
                    $ctx.HashManifestPath = $manifestPath
                    $recordedOrigin = if ($mf.hashOrigin) { $mf.hashOrigin } else { 'unknown' }
                    Write-Log "Using upstream hash from build manifest (recorded origin: $recordedOrigin)" 'WARN'
                }
            }
            Write-Log "Using upstream info from build manifest: $manifestPath"
        }
        Write-Log "Using configured version $($ctx.Version) (no update check)"
    } else {
        $info = Resolve-VersionSource -Config $Config
        $ctx.Version = $info.Version
        $ctx.Url = $info.Url
        $ctx.Fallback = $info.Fallback
        # Explicit config pin wins over the GitHub asset digest. Keep the origin
        # separate so the manifest can say which anchor was actually used.
        $ctx.ExpectedSha256 = if ($Config.ExpectedSha256) { $Config.ExpectedSha256 } else { $info.ExpectedSha256 }
        $ctx.ExpectedShaSource = if ($Config.ExpectedSha256) { 'config' } else { $info.ExpectedShaSource }
        Write-Log "Latest version: $($ctx.Version)  URL: $($ctx.Url)  hash source: $($ctx.ExpectedShaSource)"
        Write-Log "Installed version: $($Config.InstalledVersion)"

        # Byte acquisition is unified in Get-AppSourceRoot: every online app
        # resolves a version then a URL, and its bytes are cached at a
        # version-keyed path (bytes.path for archiveCache, downloads\ otherwise).
        # Invoke-Download handles hit-vs-fetch + pin/sidecar verification there.
    }
    Invoke-AppHook -AppDir $AppDir.FullName -HookName 'pre-build' -Context $ctx

    $filename = "$($Config.Id)_$($ctx.Version).paf.exe"
    $outPath = Join-Path $Tools.OutputDir $filename
    if ((Test-Path $outPath) -and -not $Force) {
        # A failed post-build self-check must not turn the next run into SKIP.
        $mfPath = "$outPath.manifest.json"
        $failedVerify = $false
        if (Test-Path -LiteralPath $mfPath) {
            try {
                $mf = Get-Content -LiteralPath $mfPath -Raw -Encoding UTF8 | ConvertFrom-Json
                if ($mf.verified -eq $false) { $failedVerify = $true }
            } catch { }
        }
        if ($failedVerify) {
            Write-Log "Existing package failed a previous self-check; rebuilding: $outPath" 'WARN'
        } else {
            Write-Log "Output already exists, skipping (use -Force to rebuild): $outPath" 'WARN'
            $ctx.Skip = $true; return $ctx
        }
    }
    if ($DryRun) {
        Write-Log "[DryRun] Would build $filename from $($ctx.Url)"
        $ctx.Skip = $true; return $ctx
    }
    return $ctx
}

# Create a unique staging tree (no destructive deletes of earlier builds).
function New-PafStaging {
    param([object]$Context)
    $id = $Context.Config.Id
    $buildTag = Get-Date -Format 'yyyyMMdd-HHmmss'
    $stageRoot = Join-Path $Context.Tools.StagingDir "${id}_$buildTag"
    $pafDir = Join-Path $stageRoot $id
    $Context.StageRoot = $stageRoot
    $Context.PafDir = $pafDir
    # No Data\ stub: the standard installer never packs it and the launcher
    # creates it at first run from [DirectoriesMove] / App\DefaultData.
    foreach ($sub in @('', 'App\AppInfo\Launcher', 'Other')) {
        New-Item -ItemType Directory -Path (Join-Path $pafDir $sub) -Force | Out-Null
    }
}

# Obtain the app source tree: explicit local copy, git-tracked frozen source,
# downloaded archive, or a single-file portable EXE. Returns the source root.
function Get-AppSourceRoot {
    param([object]$Context, [string]$InstalledSource)
    $Config = $Context.Config
    if ($InstalledSource) {
        if (-not (Test-Path -LiteralPath $InstalledSource -PathType Container)) {
            throw "InstalledSource not found: $InstalledSource"
        }
        $appRoot = Get-ArchiveRoot -ExtractDir $InstalledSource -Config $Config -MainExe $Config.MainExe
        Write-Log "Using local copy: $appRoot"
        # Explicit local input is not an upstream artifact: never reuse config's
        # CurrentDownloadUrl/ExpectedSha256 as if they described these bytes.
        $Context.SourceKind = 'installed-source'
        $Context.SourceSha256 = Get-DirectoryTreeSha256 -Path $appRoot
        $Context.HashOrigin = 'installed-source-tree'
        $Context.ExpectedShaSource = 'none'
        $Context.UpstreamUrl = $null
        $Context.UpstreamSha256 = $null
        return $appRoot
    }
    if ($Config.LocalSourceArchive) {
        # Frozen upstream whose official ZIP is small enough to git-track: unpack
        # the in-repo archive at build time (no network). Safer than tracking the
        # extracted tree because the original bytes/hash stay verifiable.
        $archive = Join-Path $Context.AppDir $Config.LocalSourceArchive
        if (-not (Test-Path -LiteralPath $archive -PathType Leaf)) {
            throw "LocalSourceArchive not found: $archive"
        }
        Write-Log "Using git-tracked archive: $archive"
        $ctxHash = Assert-ArchiveSha256Pin -Archive $archive -ExpectedSha256 $Config.ExpectedSha256 -Label 'LocalSourceArchive'
        Write-Log ("SHA256 = " + $ctxHash)
        $Context.UpstreamSha256 = $ctxHash
        $Context.SourceSha256 = $ctxHash
        $Context.UpstreamUrl = $Config.CurrentDownloadUrl   # provenance only; build is offline
        $Context.SourceKind = 'git-tracked-archive'
        $Context.HashOrigin = 'git-tracked-archive'
        $Context.ExpectedShaSource = 'git-tracked-archive'
        $extractDir = Join-Path $Context.StageRoot '_local_extract'
        Expand-Archive7z -Archive $archive -Destination $extractDir
        return (Get-ArchiveRoot -ExtractDir $extractDir -Config $Config -MainExe $Config.MainExe)
    }
    if ($Config.LocalSourceDir) {
        $appRoot = Join-Path $Context.AppDir $Config.LocalSourceDir
        if (-not (Test-Path -LiteralPath $appRoot -PathType Container)) {
            throw "LocalSourceDir not found: $appRoot"
        }
        Write-Log "Using git-tracked source files: $appRoot"
        $Context.SourceKind = 'git-tracked-dir'
        $Context.SourceSha256 = Get-DirectoryTreeSha256 -Path $appRoot
        $Context.HashOrigin = 'git-tracked-dir-tree'
        $Context.ExpectedShaSource = 'git-tracked-dir-tree'
        # configDownloadUrl in the manifest keeps the provenance hint; do not
        # present it as a verified upstream artifact for a local directory.
        $Context.UpstreamUrl = $null
        $Context.UpstreamSha256 = $null
        return $appRoot
    }
    $cache = $null
    if ($Config.ArchiveCachePath) {
        # bytes.source=archiveCache: cache at the configured version-keyed path.
        # Invoke-Download reuses it when the hash matches, so a cache hit skips
        # the network entirely ("no version change / bytes already present").
        $cache = Get-AppArchiveCachePath -Config $Config -AppDir $Context.AppDir -Tools $Context.Tools -Version $Context.Version
        $dl = $cache.Path
        # Record the repo-relative path in the manifest so the finalize job can
        # re-materialize this exact tracked cache from upstreamUrl/Sha256.
        if ($cache.Tracked) {
            $rel = $cache.Path.Substring($Context.AppDir.Length).TrimStart('\', '/') -replace '\\', '/'
            $Context.CacheFile = $rel
        }
    } else {
        # bytes.source=download: cache by URL leaf in gitignored downloads\.
        # Fixed URLs that overwrite in place should use archiveCache + {version}.
        $archiveName = Split-Path $Context.Url -Leaf
        $dl = Join-Path $Context.Tools.DownloadsDir $archiveName
    }
    $dlArgs = @{ Url = $Context.Url; Destination = $dl; Sidecar = $true }
    if ($Context.ExpectedSha256) {
        $dlArgs['Sha256'] = $Context.ExpectedSha256
        # Preserve the real anchor type for mismatch guidance. A hash reused from
        # build manifest is never a config pin, even when that manifest recorded
        # config/github-digest as its original origin.
        $dlArgs['ShaSource'] = switch ($Context.ExpectedShaSource) {
            'github-digest'    { 'github-digest' }
            'manifest-sidecar' { 'manifest-sidecar' }
            'config'           { 'config' }
            default            { 'config' }
        }
        if ($Context.ExpectedShaSource -eq 'manifest-sidecar' -and $Context.HashManifestPath) {
            $dlArgs['ManifestPath'] = $Context.HashManifestPath
        }
    }
    $usedUrl = $Context.Url
    try {
        Invoke-Download @dlArgs | Out-Null
    } catch {
        if ($Context.Fallback) {
            Write-Log "Primary download failed, trying fallback: $($Context.Fallback)" 'WARN'
            $fallbackArgs = $dlArgs.Clone(); $fallbackArgs['Url'] = $Context.Fallback
            Invoke-Download @fallbackArgs | Out-Null
            $usedUrl = $Context.Fallback
        } else { throw }
    }
    $upstreamHash = Get-FileHashSHA256 $dl
    $Context.UpstreamSha256 = $upstreamHash
    $Context.SourceSha256 = $upstreamHash
    $Context.UpstreamUrl = $usedUrl
    if ($cache) {
        # Version-keyed cache: keep only the current version's bytes.
        Remove-StaleVersionCaches -Cache $cache -KeepPath $dl
        $Context.SourceKind = if ($cache.Tracked) { 'git-tracked-archive-cache' } else { 'downloads-archive-cache' }
        Write-Log "Using versioned archive cache: $dl (tracked=$($cache.Tracked))"
    }
    # Normalize the byte anchor once, then use it for both the mismatch guidance
    # (via ExpectedShaSource) and the manifest hashOrigin. Doing this for both
    # cache and fresh-download paths is essential: an archiveCache with a config
    # pin previously left HashOrigin null, which Write-BuildManifest turned into
    # "none" instead of "config" (a documented-enum violation).
    $Context.ExpectedShaSource = Resolve-HashOrigin $Context.ExpectedShaSource
    $Context.HashOrigin = $Context.ExpectedShaSource
    Write-Log "Verifying SHA256: $dl"
    Write-Log ("SHA256 = " + $upstreamHash)
    if ($Config.SingleFileExe) {
        $extractDir = Join-Path $Context.StageRoot '_single'
        New-Item -ItemType Directory -Path $extractDir -Force | Out-Null
        Copy-Item -LiteralPath $dl -Destination (Join-Path $extractDir $Config.MainExe) -Force
        return $extractDir
    }
    $extractDir = Join-Path $Context.StageRoot '_extract'
    Expand-Archive7z -Archive $dl -Destination $extractDir
    return (Get-ArchiveRoot -ExtractDir $extractDir -Config $Config -MainExe $Config.MainExe)
}

# Copy app files into PAF App\<AppDirName>, excluding runtime data dirs and
# known over-long build artifacts. Normalizes a versioned exe to a stable name.
function Copy-AppFilesIntoPaf {
    param([object]$Context, [string]$AppRoot)
    $Config = $Context.Config
    $targetAppDir = Join-Path $Context.PafDir "App\$($Config.AppDirName)"
    New-Item -ItemType Directory -Path $targetAppDir -Force | Out-Null
    Write-Log "Copying app files to $targetAppDir"
    $rcArgs = @($AppRoot, $targetAppDir, '/E', '/R:0', '/W:0', '/NFL', '/NDL', '/NJH', '/NJS', '/NP')
    $xdDirs = @()
    foreach ($d in $Config.DataDirectories) {
        # Runtime data dirs belong in PAF Data, never in App (no personal data).
        $xdDirs += "/XD"; $xdDirs += (Join-Path $AppRoot $d.Target)
    }
    if ($Config.ExcludePaths) {
        foreach ($p in $Config.ExcludePaths) { $xdDirs += "/XD"; $xdDirs += (Join-Path $AppRoot $p) }
    }
    $xdDirs += @('/XD', 'obj', '/XF', '*.tlog', '*.nativecodeanalysis.xml', '*.lastbuildstate')
    $rcArgs += $xdDirs
    & robocopy.exe @rcArgs | Out-Null
    if ($LASTEXITCODE -ge 8) { throw "robocopy failed with exit $LASTEXITCODE" }
    # Top-level hidden markers (e.g. Termark's .portable) that robocopy may skip.
    Get-ChildItem -Path $AppRoot -Force -File | Where-Object { $_.Name.StartsWith('.') } | ForEach-Object {
        Copy-Item -Path $_.FullName -Destination (Join-Path $targetAppDir $_.Name) -Force
    }
    if ($Config.LauncherExe) {
        $found = Find-MainExe -Dir $targetAppDir -Config $Config
        if (-not $found) { throw "LauncherExe requested but no exe matched '$($Config.MainExePattern)' in $targetAppDir" }
        if ($found.Name -ne $Config.LauncherExe) {
            Rename-Item -LiteralPath $found.FullName -NewName $Config.LauncherExe -Force
            Write-Log "Renamed main exe '$($found.Name)' -> '$($Config.LauncherExe)'"
        }
        $Config.MainExe = $Config.LauncherExe
    }
    return $targetAppDir
}

# Create Data\ stubs and seed default data. The standard installer never packs
# Data\, so first-run defaults must live in App\DefaultData\ (SeedDataFiles) or
# be copied from App\ (DataFiles) -- see IMPLEMENTATION_NOTES 4.5.
function Initialize-PafData {
    param([object]$Context, [string]$AppRoot, [string]$TargetAppDir)
    # Only App\DefaultData\ is packaged by the standard installer (it lives
    # under App\*). Staging PAF\Data\ stubs/seeds were dead code: the installer
    # never packs Data\, so those files never reached .paf.exe and only gave a
    # false sense that first-run data was pre-seeded. Runtime Data\ is created
    # by the launcher from [DirectoriesMove]/[FilesMove] / DefaultData instead.
    $Config = $Context.Config
    $pafDir = $Context.PafDir
    if ($Config.SeedDataFiles) {
        foreach ($sd in $Config.SeedDataFiles) {
            $srcFile = Join-Path $AppRoot $sd.From
            $dstFile = Join-Path $pafDir "App\DefaultData\$($sd.To)"
            $dstParent = Split-Path $dstFile -Parent
            if ($dstParent -and -not (Test-Path $dstParent)) { New-Item -ItemType Directory -Path $dstParent -Force | Out-Null }
            if (Test-Path -LiteralPath $srcFile) {
                Copy-Item -LiteralPath $srcFile -Destination $dstFile -Force
                Write-Log "Seeded App\DefaultData\$($sd.To) from upstream: $($sd.From)"
            } else {
                Write-Log "SeedDataFiles entry '$($sd.From)' not found in upstream app root" 'WARN'
            }
        }
    }
}

# Layer app-specific resources\ then network BundledFiles into App\.
function Add-AppResources {
    param([object]$Context, [string]$TargetAppDir)
    $resDir = Join-Path $Context.AppDir 'resources'
    if (Test-Path -LiteralPath $resDir) {
        $resFiles = @(Get-ChildItem -LiteralPath $resDir -Recurse -File | Where-Object { $_.Name -ne '.gitkeep' })
        if ($resFiles.Count -gt 0) {
            Write-Log "Copying $($resFiles.Count) app resource file(s) into App dir"
            & robocopy.exe $resDir $TargetAppDir '/E' '/R:0' '/W:0' '/NFL' '/NDL' '/NJH' '/NJS' '/NP' '/XF' '.gitkeep' | Out-Null
            if ($LASTEXITCODE -ge 8) { throw "robocopy resources failed with exit $LASTEXITCODE" }
        }
    }
    Copy-BundledFiles -Config $Context.Config -Version $Context.Version -TargetAppDir $TargetAppDir -Tools $Context.Tools
}

# Write appinfo/launcher/installer metadata and copy icons + help.html.
function Write-PafMetadata {
    param([object]$Context)
    $Config = $Context.Config
    $pafDir = $Context.PafDir
    $id = $Config.Id
    Write-Utf8NoBom (Join-Path $pafDir 'App\AppInfo\appinfo.ini') (New-AppInfoIni -Config $Config -Version $Context.Version)
    Write-Utf8NoBom (Join-Path $pafDir "App\AppInfo\Launcher\$id.ini") (New-LauncherIni -Config $Config)
    Write-Utf8NoBom (Join-Path $pafDir 'App\AppInfo\installer.ini') (New-InstallerIni -Config $Config)

    $splashSrc = Join-Path $Context.AppDir 'resources\splash.jpg'
    $splashDst = Join-Path $pafDir 'App\AppInfo\Launcher\splash.jpg'
    if (Test-Path -LiteralPath $splashSrc) {
        Copy-Item -LiteralPath $splashSrc -Destination $splashDst -Force
        Write-Log "Using custom splash from $splashSrc"
    }

    $dstIcons = Join-Path $pafDir 'App\AppInfo'
    $customIcons = Join-Path $Context.AppDir 'icons'
    if ((Test-Path -LiteralPath $customIcons) -and (Get-ChildItem -Path $customIcons -Filter 'appicon*' -File)) {
        $iconFiles = Get-ChildItem -Path $customIcons -Filter 'appicon*' -File
        Write-Log "Using custom icons from $customIcons"
    } else {
        $tplIcons = Join-Path $Context.Tools.TemplateDir 'App\AppInfo'
        $iconFiles = Get-ChildItem -Path $tplIcons -Filter 'appicon*' -File
        Write-Log "Custom icons not found; using template icons" 'WARN'
    }
    foreach ($icon in $iconFiles) { Copy-Item $icon.FullName (Join-Path $dstIcons $icon.Name) -Force }
    Copy-Item (Join-Path $Context.Tools.TemplateDir 'help.html') (Join-Path $pafDir 'help.html') -Force
}

# Write a machine-readable build manifest next to the produced installer. It
# records upstream provenance (URL + SHA256), source kind, toolchain fingerprint
# and the final package hash. -NoUpdateCheck reads Url/Version back from here,
# removing the CurrentDownloadUrl double-write that could pair a new version
# with a stale URL.
function Write-BuildManifest {
    param([object]$Context, [string]$PackagePath)
    $Config = $Context.Config
    $script = Join-Path $PSScriptRoot 'build.ps1'
    $common = Join-Path $PSScriptRoot 'common.ps1'
    $toolHashes = [ordered]@{}
    foreach ($p in @($script, $common, $Context.Tools.SevenZip)) {
        if (Test-Path -LiteralPath $p) { $toolHashes[(Split-Path $p -Leaf)] = Get-FileHashSHA256 $p }
    }
    # Pin the official launcher/installer/template package hashes used by
    # bootstrap.ps1 as well, so a toolchain swap is visible in the manifest.
    foreach ($spec in (Get-BootstrapToolSpecs)) {
        $toolHashes["$($spec.Name)PackageSha256"] = $spec.Sha
        $keyPath = Join-Path $spec.Dest $spec.Key
        if (Test-Path -LiteralPath $keyPath) {
            $toolHashes["$($spec.Name)KeySha256"] = Get-FileHashSHA256 $keyPath
        }
    }
    # Provenance only: these hashes describe the inputs that produced this
    # package. Nothing compares them to decide whether to rebuild — the
    # Release tag is just <AppId>-<Version>, and directory changes are picked
    # up by paths-filter on push.
    $buildInputs = [ordered]@{
        configSha256    = Get-FileHashSHA256 (Join-Path $Context.AppDir 'config.json')
        resourcesSha256 = Get-DirectoryTreeSha256 -Path (Join-Path $Context.AppDir 'resources')
        hooksSha256     = Get-DirectoryTreeSha256 -Path (Join-Path $Context.AppDir 'hooks')
        iconsSha256     = Get-DirectoryTreeSha256 -Path (Join-Path $Context.AppDir 'icons')
        filesSha256     = Get-DirectoryTreeSha256 -Path (Join-Path $Context.AppDir 'files')
    }
    $sourceKind = if ($Context.SourceKind) { $Context.SourceKind } else { 'downloaded' }
    $hashOrigin = if ($Context.HashOrigin) { $Context.HashOrigin }
                  elseif ($sourceKind -eq 'downloaded') { $Context.ExpectedShaSource }
                  else { 'none' }
    $cacheFile = if ($Context.CacheFile) { [string]$Context.CacheFile } else { $null }
    $manifest = [ordered]@{
        schema            = 1
        appId             = $Config.Id
        name              = $Config.Name
        version           = $Context.Version
        buildTime         = (Get-Date).ToString('o')
        sourceKind        = $sourceKind
        upstreamUrl       = $Context.UpstreamUrl   # null for explicit local sources
        upstreamSha256    = $Context.UpstreamSha256
        sourceSha256      = $Context.SourceSha256
        hashOrigin        = $hashOrigin
        configDownloadUrl = $Config.CurrentDownloadUrl   # provenance hint only
        dimensions        = $Config._dims                # authored 3D model (probe/source/shape/tracked)
        # Repo-relative path of a git-tracked versioned archiveCache (e.g.
        # "files/hashmyfiles-2.53.zip"). Absent for all other apps. finalize.ps1
        # uses it with upstreamUrl/upstreamSha256 to re-materialize the bytes.
        cacheFile         = $cacheFile
        packageFile       = Split-Path $PackagePath -Leaf
        packageSha256     = Get-FileHashSHA256 $PackagePath
        verified          = $null                   # patched by -Verify after build
        toolchainSha256   = $toolHashes
        buildInputsSha256 = $buildInputs
    }
    $manifestPath = "$PackagePath.manifest.json"
    Write-Utf8NoBom $manifestPath (($manifest | ConvertTo-Json -Depth 8) + "`n")
    Write-Log "Build manifest written: $manifestPath"
    return $manifestPath
}

# Patch the verification state after a standalone build or a failed self-check.
function Set-BuildManifestVerified {
    param([string]$PackagePath, [bool]$Verified)
    $manifestPath = "$PackagePath.manifest.json"
    if (-not (Test-Path -LiteralPath $manifestPath)) { return }
    try {
        $mf = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $mf = $mf | Add-Member -NotePropertyName 'verified' -NotePropertyValue $Verified -Force -PassThru
        $mf = $mf | Add-Member -NotePropertyName 'verifiedAt' -NotePropertyValue ((Get-Date).ToString('o')) -Force -PassThru
        Write-Utf8NoBom $manifestPath (($mf | ConvertTo-Json -Depth 8) + "`n")
    } catch {
        Write-Log "Could not update verification state in $manifestPath : $_" 'WARN'
    }
}

# Quarantine a package that failed -Verify so a plain rerun cannot SKIP it and
# so the failed bytes remain available for inspection.
function Move-FailedPackage {
    param([string]$PackagePath)
    $failedRoot = Join-Path $tools.OutputDir '_failed'
    New-Item -ItemType Directory -Path $failedRoot -Force | Out-Null
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $leaf = Split-Path $PackagePath -Leaf
    $dest = Join-Path $failedRoot "$leaf.$stamp"
    Move-Item -LiteralPath $PackagePath -Destination $dest -Force
    $manifestPath = "$PackagePath.manifest.json"
    if (Test-Path -LiteralPath $manifestPath) {
        Move-Item -LiteralPath $manifestPath -Destination "$dest.manifest.json" -Force
    }
    Write-Log "Quarantined failed package: $dest" 'WARN'
}

# Compile launcher + installer and run the post-package hook.
function Complete-PafBuild {
    param([object]$Context)
    Build-Launcher -PafDir $Context.PafDir -Config $Context.Config -Version $Context.Version
    $Context.PafFile = Build-Installer -PafDir $Context.PafDir -Config $Context.Config -Version $Context.Version
    Invoke-AppHook -AppDir $Context.AppDir -HookName 'post-package' -Context $Context
    Write-BuildManifest -Context $Context -PackagePath $Context.PafFile | Out-Null
}

# ---- main: thin orchestration over the stages above ----
$resolved = $null
if ($PlanEntry) {
    try { $resolved = $PlanEntry | ConvertFrom-Json }
    catch { throw "Invalid -PlanEntry JSON: $_" }
}
$appDirs = Get-AppDirs -Name $App
$results = @()

foreach ($appDir in $appDirs) {
    Write-Log "===== Building $($appDir.Name) ====="
    # Isolate each app so `-App all` builds the rest and reports a summary
    # instead of aborting on the first failure (config errors, dead links...).
    try {
        $ctx = Initialize-BuildContext -AppDir $appDir -Tools $tools -Resolved $resolved -NoUpdateCheck:$NoUpdateCheck -UseLocalSource:([bool]$InstalledSource) -Force:$Force -DryRun:$DryRun
        if ($ctx.Skip) {
            $results += [pscustomobject]@{ App = $appDir.Name; Result = 'SKIP'; Version = $ctx.Version; Detail = 'output exists or DryRun' }
            continue
        }

        New-PafStaging -Context $ctx
        $appRoot = Get-AppSourceRoot -Context $ctx -InstalledSource $InstalledSource
        $targetAppDir = Copy-AppFilesIntoPaf -Context $ctx -AppRoot $appRoot
        Initialize-PafData -Context $ctx -AppRoot $appRoot -TargetAppDir $targetAppDir
        Add-AppResources -Context $ctx -TargetAppDir $targetAppDir
        Invoke-AppHook -AppDir $appDir.FullName -HookName 'pre-package' -Context $ctx
        Write-PafMetadata -Context $ctx
        Complete-PafBuild -Context $ctx

        if ($Verify) {
            Write-Log "Self-checking produced installer..."
            try {
                & (Join-Path $PSScriptRoot 'verify.ps1') -Package $ctx.PafFile -Quiet
                if ($LASTEXITCODE -ne 0) { throw "Post-build verification failed for $($ctx.Config.Id)" }
                Set-BuildManifestVerified -PackagePath $ctx.PafFile -Verified $true
            } catch {
                Set-BuildManifestVerified -PackagePath $ctx.PafFile -Verified $false
                try { Move-FailedPackage -PackagePath $ctx.PafFile } catch { Write-Log "Could not quarantine failed package: $_" 'WARN' }
                throw
            }
        }
        if ($CleanStage -and $ctx.StageRoot -and (Test-Path -LiteralPath $ctx.StageRoot)) {
            Remove-Item -LiteralPath $ctx.StageRoot -Recurse -Force
            Write-Log "Removed staging: $($ctx.StageRoot)"
        }

        # One version per app in output\: after a successful build, prune this
        # app's older-version manifests + installers. Releases hold history.
        # Skipped apps are left untouched (their manifest is already current).
        if (-not $NoPruneStale) {
            $pruned = Remove-StaleVersionArtifacts -OutputDir $tools.OutputDir -AppId $ctx.Config.Id -KeepVersion $ctx.Version
            if ($pruned -and $pruned.Count -gt 0) {
                Write-Log "Pruned stale artifacts of $($ctx.Config.Id): $($pruned -join ', ')"
            }
        }

        Write-Log "DONE: $($ctx.Config.Id) $($ctx.Version)" 'OK'
        $results += [pscustomobject]@{ App = $appDir.Name; Result = 'OK'; Version = $ctx.Version; Detail = '' }
    } catch {
        Write-Log "FAILED: $($appDir.Name) - $_" 'ERROR'
        $results += [pscustomobject]@{ App = $appDir.Name; Result = 'FAIL'; Version = '-'; Detail = ($_ | Out-String).Trim() }
    }
}

if ($appDirs.Count -gt 1 -or @($results | Where-Object Result -eq 'FAIL').Count -gt 0) {
    Write-Host ""
    Write-Host "===== Build summary ====="
    $results | Format-Table -AutoSize | Out-Host
}
$failed = @($results | Where-Object Result -eq 'FAIL')
if ($failed.Count -gt 0) {
    Write-Log "$($failed.Count) of $($results.Count) app(s) failed: $(($failed.App) -join ', ')" 'ERROR'
    exit 1
}
exit 0
