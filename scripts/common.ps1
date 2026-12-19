# Shared helpers for portable-apps-packager
# Requires PowerShell 5.1+

$ErrorActionPreference = 'Stop'

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $line = "[$ts] [$Level] $Message"
    switch ($Level) {
        'ERROR' { Write-Host $line -ForegroundColor Red }
        'WARN'  { Write-Host $line -ForegroundColor Yellow }
        'OK'    { Write-Host $line -ForegroundColor Green }
        default { Write-Host $line }
    }
    if ($script:LogFile) {
        Add-Content -Path $script:LogFile -Value $line -Encoding UTF8
    }
}

function Get-RepoRoot {
    return (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
}

# Each app now lives in apps\<name>\ with config.json inside.
# Returns DirectoryInfo objects, excluding names starting with '_' (templates).
function Get-AppDirs {
    param([string]$Name)
    $appsRoot = (Get-ToolPaths).AppsDir
    if ($Name -and $Name -ne 'all') {
        $dir = Join-Path $appsRoot $Name
        if (-not (Test-Path -LiteralPath (Join-Path $dir 'config.json'))) {
            throw "App '$Name' not found: expected $dir\config.json"
        }
        return @(Get-Item -LiteralPath $dir)
    }
    return @(Get-ChildItem -LiteralPath $appsRoot -Directory | Where-Object {
        $_.Name -notlike '_*' -and (Test-Path -LiteralPath (Join-Path $_.FullName 'config.json'))
    } | Sort-Object Name)
}

# Read apps\<name>\config.json into a PSCustomObject.
# Normalizes the polymorphic data-mapping fields here so the rest of the engine
# only ever sees uniform objects:
#   DataDirectories: string "x" -> {Name="x"; Target="x"}
#   SeedDataFiles:   string "x" -> {From="x"; To="x"}
# This keeps the shorthand syntax in config files without repeating the
# string-vs-object branch at every consumer.
function Read-AppConfig {
    param([string]$AppDir)
    $path = Join-Path $AppDir 'config.json'
    if (-not (Test-Path -LiteralPath $path)) { throw "Missing config: $path" }
    $cfg = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($cfg.DataDirectories) {
        $cfg.DataDirectories = @($cfg.DataDirectories | ForEach-Object {
            if ($_ -is [string]) { [pscustomobject]@{ Name = $_; Target = $_ } } else { $_ }
        })
    }
    if ($cfg.SeedDataFiles) {
        $cfg.SeedDataFiles = @($cfg.SeedDataFiles | ForEach-Object {
            if ($_ -is [string]) { [pscustomobject]@{ From = $_; To = $_ } } else { $_ }
        })
    }
    Assert-AppConfig -Config $cfg -Path $path
    return $cfg
}

# Validate config so a typo (e.g. DataDirectoris) fails loudly instead of
# silently producing a package with no data mapping. Unknown keys are only a
# WARN: underscore-prefixed keys are documentation notes and future fields
# should not break older checkouts. Required/enum mistakes are hard errors.
function Assert-AppConfig {
    param([object]$Config, [string]$Path)
    $label = Split-Path $Path -Parent | Split-Path -Leaf
    $errors = @()

    foreach ($req in @('Id', 'Name', 'AppDirName', 'MainExe', 'Category', 'License', 'VersionSource')) {
        if (-not $Config.PSObject.Properties[$req] -or $null -eq $Config.$req -or $Config.$req -eq '') {
            $errors += "missing required field '$req'"
        }
    }
    $validCategories = @('Accessibility','Development','Education','Games','Graphics & Pictures','Internet','Music & Video','Office','Security','Utilities')
    if ($Config.Category -and $validCategories -notcontains $Config.Category) {
        $errors += "Category '$($Config.Category)' is not a valid PortableApps category"
    }
    if ($Config.RunAsAdmin -and @('force','try','compile-force') -notcontains $Config.RunAsAdmin) {
        $errors += "RunAsAdmin '$($Config.RunAsAdmin)' must be one of: force, try, compile-force"
    }
    $vsTypes = @('GitHub', 'UrlYaml', 'UrlHtml', 'Manual')
    $vs = $Config.VersionSource
    if ($vs -and -not $vs.Type) {
        $errors += "VersionSource.Type is required"
    } elseif ($vs -and $vsTypes -notcontains $vs.Type) {
        $errors += "VersionSource.Type '$($vs.Type)' must be one of: $($vsTypes -join ', ')"
    }
    if ($vs -and $vs.Type -eq 'Manual' -and -not $Config.InstalledVersion) {
        $errors += "Manual VersionSource requires InstalledVersion"
    }
    if ($vs -and $vs.Type -eq 'GitHub' -and (-not $vs.Owner -or -not $vs.Repo -or -not $vs.AssetPattern)) {
        $errors += "GitHub VersionSource requires Owner, Repo and AssetPattern"
    }
    # Catch missing build-time fields here; Resolve-VersionSource would only
    # discover them later (or, for UrlHtml, fail while matching the download).
    if ($vs -and $vs.Type -eq 'UrlYaml' -and
        (-not $vs.VersionUrl -or -not $vs.VersionRegex -or -not $vs.DownloadUrlTemplate)) {
        $errors += "UrlYaml VersionSource requires VersionUrl, VersionRegex and DownloadUrlTemplate"
    }
    if ($vs -and $vs.Type -eq 'UrlHtml') {
        if (-not $vs.VersionUrl -or -not $vs.VersionRegex) {
            $errors += "UrlHtml VersionSource requires VersionUrl and VersionRegex"
        }
        if (-not $vs.DownloadUrlRegex -and -not $vs.DownloadUrlTemplate) {
            $errors += "UrlHtml VersionSource requires DownloadUrlRegex or DownloadUrlTemplate"
        }
    }
    # Fail at config load instead of surfacing a confusing "SHA256 mismatch"
    # deep inside the download step. Empty string means "no pin" (template).
    if ($Config.PSObject.Properties['ExpectedSha256'] -and $Config.ExpectedSha256 -and
        $Config.ExpectedSha256 -notmatch '^[0-9a-fA-F]{64}$') {
        $errors += "ExpectedSha256 must be 64 hex characters or empty"
    }

    if ($errors.Count -gt 0) {
        throw "Invalid config $Path for '$label': $($errors -join '; ')"
    }

    # Spell-check known keys against the schema; unknown non-note keys are a
    # warning so a single-character typo is visible without blocking builds.
    $known = @('Id','Name','Publisher','Homepage','Category','Description','Language','License',
        'VersionSource','InstalledVersion','CurrentDownloadUrl','ExpectedSha256','LocalSourceArchive','LocalSourceDir',
        'AppDirName','MainExe','MainExePattern','LauncherExe','CommandLineArguments','WorkingDirectory',
        'DataFiles','DataDirectories','ExternalDataDirectories','SeedDataFiles','BundledFiles',
        'RunAsAdmin','SingleFileExe','CacheDownloadByVersion','ExcludePaths','PackageVersionOverride','ArchiveRoot')
    $actual = @($Config.PSObject.Properties.Name | Where-Object { $_ -notlike '_*' })
    foreach ($k in $actual) {
        if ($known -notcontains $k) { Write-Log "[$label] unknown config field '$k' (check for typos)" 'WARN' }
    }
}

# Resolve upstream version + download info for an app config. Single source of
# truth shared by build.ps1 (needs Url/Asset/Fallback) and check.ps1 (needs only
# Version/ReleaseDate). -VersionOnly skips asset/download matching so a broken
# or changed download link cannot break a pure version check.
function Resolve-VersionSource {
    param([object]$Config, [switch]$VersionOnly)
    $vs = $Config.VersionSource
    if ($vs.Type -eq 'GitHub') {
        $release = Get-GitHubLatestRelease -Owner $vs.Owner -Repo $vs.Repo -TagPrefix $vs.TagPrefix
        $version = Get-SemVer $release.tag_name
        $result = @{ Version = $version; ReleaseDate = $release.published_at; Url = $null; AssetName = $null; Fallback = $null; ExpectedSha256 = $null; ExpectedShaSource = 'none' }
        if ($VersionOnly) { return $result }
        $asset = $release.assets | Where-Object { $_.name -like ($vs.AssetPattern -replace '\{version\}', $version) } | Select-Object -First 1
        if (-not $asset) { throw "Asset not found in $($vs.Owner)/$($vs.Repo) release $($release.tag_name) matching $($vs.AssetPattern)" }
        $result.Url = $asset.browser_download_url
        $result.AssetName = $asset.name
        # GitHub's public API exposes the asset digest as "sha256:<hex>". Use it
        # as an integrity anchor so the main binary is verified, not just logged.
        # Older/other endpoints may omit it -> falls back to a config pin or a
        # first-seen sidecar hash (see Invoke-Download).
        if ($asset.digest -and $asset.digest -match '^sha256:([0-9a-fA-F]{64})$') {
            $result.ExpectedSha256 = $Matches[1].ToLowerInvariant()
            $result.ExpectedShaSource = 'github-digest'
        }
        return $result
    }
    if ($vs.Type -eq 'UrlYaml' -or $vs.Type -eq 'UrlHtml') {
        Write-Log "Fetching version from $($vs.VersionUrl)"
        $text = Invoke-WebText -Uri $vs.VersionUrl
        $m = [regex]::Match($text, $vs.VersionRegex)
        if (-not $m.Success) { throw "Cannot match version regex in $($vs.VersionUrl)" }
        $version = Get-SemVer $m.Groups[1].Value
        $releaseDate = ''
        if ($vs.Type -eq 'UrlYaml') {
            $d = [regex]::Match($text, "releaseDate:\s*'([^']+)'")
            if ($d.Success) { $releaseDate = $d.Groups[1].Value }
        }
        $result = @{ Version = $version; ReleaseDate = $releaseDate; Url = $null; AssetName = $null; Fallback = $null; ExpectedSha256 = $null; ExpectedShaSource = 'none' }
        if ($VersionOnly) { return $result }
        if ($vs.Type -eq 'UrlYaml') {
            $dl = $vs.DownloadUrlTemplate -replace '\{version\}', $version
            $result.Url = $dl
            $result.AssetName = [System.IO.Path]::GetFileName($dl)
            if ($vs.FallbackUrlTemplate) { $result.Fallback = $vs.FallbackUrlTemplate -replace '\{version\}', $version }
        } else {
            if ($vs.DownloadUrlRegex) {
                $dm = [regex]::Match($text, $vs.DownloadUrlRegex)
                if (-not $dm.Success) { throw "Cannot match download URL regex in $($vs.VersionUrl)" }
                $dl = $dm.Groups[1].Value -replace '\{version\}', $version
            } elseif ($vs.DownloadUrlTemplate) {
                $dl = $vs.DownloadUrlTemplate -replace '\{version\}', $version
            } else {
                throw "UrlHtml for $($Config.Id) needs DownloadUrlRegex or DownloadUrlTemplate"
            }
            if ($dl -match '^/') { $dl = ([uri]$vs.VersionUrl).GetLeftPart([uri]::Partial) + $dl }
            $result.Url = $dl
            $result.AssetName = [System.IO.Path]::GetFileName($dl)
        }
        return $result
    }
    if ($vs.Type -eq 'Manual') {
        # Upstream is frozen: the version is authoritative in config and the
        # binary lives in the repo (LocalSourceDir), so no network lookup.
        if (-not $Config.InstalledVersion) { throw "Manual VersionSource needs InstalledVersion" }
        return @{
            Version = $Config.InstalledVersion; ReleaseDate = ''; Url = $Config.CurrentDownloadUrl
            AssetName = $null; Fallback = $null; ExpectedSha256 = $Config.ExpectedSha256
            ExpectedShaSource = if ($Config.ExpectedSha256) { 'config' } else { 'none' }
        }
    }
    throw "Unknown VersionSource.Type: $($vs.Type)"
}

# Run an optional per-app hook: apps\<name>\hooks\<HookName>.ps1.
# Hook must declare: param([hashtable]$Context). It receives a mutable context
# so it can adjust paths/version or patch files. Missing hook = no-op.
function Invoke-AppHook {
    param(
        [string]$AppDir,
        [string]$HookName,
        [hashtable]$Context
    )
    $hook = Join-Path $AppDir "hooks\$HookName.ps1"
    if (-not (Test-Path -LiteralPath $hook)) { return }
    Write-Log "[$($Context.Name)] hook: $HookName"
    try {
        & $hook $Context
    } catch {
        throw "Hook '$HookName' failed for $($Context.Name): $_"
    }
}

function Read-IniSection {
    param([string]$Path, [string]$Section)
    $result = @{}
    if (-not (Test-Path $Path)) { return $result }
    $inSection = $false
    foreach ($raw in Get-Content -Path $Path -Encoding UTF8) {
        $line = $raw.Trim()
        if ($line -match '^\[(.+)\]$') {
            $inSection = ($Matches[1] -ieq $Section)
            continue
        }
        if ($inSection -and $line -match '^([^=;]+)=(.*)$') {
            $result[$Matches[1].Trim()] = $Matches[2].Trim()
        }
    }
    return $result
}

function Get-SemVer {
    param([string]$Version)
    # Extract digits: "v1.2.3" / "1.10.0" -> "1.10.0"
    $m = [regex]::Match($Version, '(\d+(?:\.\d+)*)')
    if (-not $m.Success) { throw "Cannot parse version from '$Version'" }
    return $m.Groups[1].Value
}

function ConvertTo-PackageVersion {
    param([string]$Version)
    $v = Get-SemVer $Version
    $parts = $v.Split('.')
    while ($parts.Count -lt 4) { $parts += '0' }
    if ($parts.Count -gt 4) { $parts = $parts[0..3] }
    return ($parts -join '.')
}

function Get-FileHashSHA256 {
    param([string]$Path)
    return (Get-FileHash -Path $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

# Hash an in-memory UTF-8 string without writing a temp file. Used by the
# directory-tree fingerprint below and by text-based manifest updates.
function Get-TextSha256 {
    param([string]$Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
        return ([System.BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-', '').ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
}

# Stable fingerprint for a git-tracked directory: relative paths (forward
# slashes) and per-file SHA256, ordinal-sorted, joined with LF. Properties like
# timestamps and enumerated order are ignored. .gitkeep placeholders carry no
# build input, so they are excluded too.
function Get-DirectoryTreeSha256 {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return $null }
    $root = (Resolve-Path -LiteralPath $Path).Path
    $entries = [System.Collections.Generic.List[string]]::new()
    Get-ChildItem -LiteralPath $root -Recurse -File -Force | Where-Object { $_.Name -ne '.gitkeep' } | ForEach-Object {
        $rel = $_.FullName.Substring($root.Length).TrimStart('\', '/').Replace('\', '/')
        $entries.Add("$rel`t$(Get-FileHashSHA256 $_.FullName)")
    }
    $arr = $entries.ToArray()
    [Array]::Sort($arr, [System.StringComparer]::Ordinal)
    return Get-TextSha256 -Text ($arr -join "`n")
}

# Bootstrap tool package specs live here so bootstrap.ps1 and build manifests
# share one authoritative list (URL + pinned SHA256). No need to parse scripts.
function Get-BootstrapToolSpecs {
    $tools = Get-ToolPaths
    return @(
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
}

function Get-ToolPaths {
    $root = Get-RepoRoot
    return @{
        Root           = $root
        AppsDir        = Join-Path $root 'apps'
        DownloadsDir   = Join-Path $root 'downloads'
        StagingDir     = Join-Path $root 'staging'
        OutputDir      = Join-Path $root 'output'
        LogsDir        = Join-Path $root 'logs'
        SevenZip       = Join-Path $root 'src\tools\7zip\7z.exe'
        LauncherTool   = Join-Path $root 'src\tools\launcher'
        InstallerTool  = Join-Path $root 'src\tools\installer'
        TemplateDir    = Join-Path $root 'src\tools\template\AppNamePortable'
    }
}

# Ensure full 7-Zip is available at $tools.SevenZip (src\tools\7zip\7z.exe).
# The full console build is needed because 7za.exe from the "extra" package
# lacks the NSIS and PE codecs used by bootstrap.ps1 and import_icons.ps1.
# It ships only inside the official x64 installer (a 7z self-extracting
# archive), so we bootstrap it with the standalone 7zr.exe: download both from
# GitHub on demand, verify SHA256, then extract just 7z.exe + 7z.dll.
# Cache lives in downloads\ (gitignored); extraction in src\tools\7zip\ (gitignored).
function Ensure-SevenZip {
    $tools = Get-ToolPaths
    $seven = $tools.SevenZip
    if (Test-Path -LiteralPath $seven) { return $seven }

    $version = '26.06'
    $bootUrl = 'https://github.com/ip7z/7zip/releases/download/26.06/7zr.exe'
    $bootSha = 'e80db2dad715a6c5adabe292d31ed54e11f4e9b99ca349827b50573b175891bc'
    $pkgUrl  = 'https://github.com/ip7z/7zip/releases/download/26.06/7z2606-x64.exe'
    $pkgSha  = '9b697f65ecc2d9b0152f5ee96d72dde522a7827690349d9307935dacf40f42ec'

    $boot = Join-Path $tools.DownloadsDir '7zr.exe'
    $pkg  = Join-Path $tools.DownloadsDir '7z2606-x64.exe'
    Invoke-Download -Url $bootUrl -Destination $boot -Sha256 $bootSha -ShaSource 'tool-pin' -TimeoutSec 300 | Out-Null
    Invoke-Download -Url $pkgUrl  -Destination $pkg  -Sha256 $pkgSha  -ShaSource 'tool-pin' -TimeoutSec 300 | Out-Null

    $dir = Split-Path -Parent $seven
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    Write-Log "Extracting 7-Zip $version with 7zr..."
    & $boot x -y "-o$dir" $pkg 7z.exe 7z.dll | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "7zr failed to extract 7-Zip (exit $LASTEXITCODE)" }
    if (-not (Test-Path -LiteralPath $seven)) { throw "7-Zip extraction did not produce $seven" }
    Write-Log "7-Zip $version ready at $seven" 'OK'
    return $seven
}

function Expand-Archive7z {
    param([string]$Archive, [string]$Destination)
    $seven = Ensure-SevenZip
    New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    & $seven x -y "-o$Destination" $Archive | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "7-Zip failed to extract $Archive (exit $LASTEXITCODE)" }
}

# Human-readable SHA256 mismatch diagnosis. Kept as a pure function so the
# recovery steps can be regression-tested without performing a real download.
# 'manifest-sidecar' is a hash reused from a previous build manifest: even if
# that manifest recorded a config/GitHub origin, the value is now a historical
# baseline and must not be presented as an editable config pin.
function Get-DownloadMismatchMessage {
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('auto','config','github-digest','bundled-pin','tool-pin','manifest-sidecar','sidecar')]
        [string]$Source,
        [string]$Destination,
        [string]$SidecarPath,
        [string]$ManifestPath
    )
    $manifestText = if ($ManifestPath) { " '$ManifestPath'" } else { '' }
    $anchor = switch ($Source) {
        'config'           { 'config.json ExpectedSha256 pin' }
        'github-digest'    { 'GitHub release asset digest' }
        'bundled-pin'      { 'BundledFiles fixed SHA256 pin' }
        'tool-pin'         { 'hard-coded official tool SHA256' }
        'manifest-sidecar' { "previous upstream SHA256 recorded in build manifest$manifestText" }
        default            { 'recorded SHA256 sidecar (first-seen baseline)' }
    }
    $recovery = switch ($Source) {
        'config' {
            "Confirm whether upstream replaced the package, then update ExpectedSha256 in config.json. Deleting the cache or sidecar will NOT change this pinned expectation."
        }
        'github-digest' {
            "Retry the download; if it keeps failing, check the upstream release/CDN or your proxy, and do not bypass the digest check."
        }
        'bundled-pin' {
            "This bundled file is pinned in config.json. Verify the downloaded file (URL/proxy) and update its SHA256 if upstream intentionally changed it; deleting the cache will NOT bypass this pin."
        }
        'tool-pin' {
            "Downloaded bytes are not the official pinned tool. Check the URL or proxy; do NOT delete the cache to bypass a hard-coded official hash."
        }
        'manifest-sidecar' {
            "This version's build manifest$manifestText recorded the previous upstream hash. Preferred recovery: run a normal build without -NoUpdateCheck so the URL and digest are resolved again. Or, after verification, set an explicit ExpectedSha256 in config.json; the config pin wins and the manifest can still supply the URL, so deleting it is unnecessary. Only if you must rebuild offline with -NoUpdateCheck, confirm the manifest's upstreamUrl still points to the intended version (network-sourced apps only keep the URL in the manifest; frozen apps keep it in config.json), then delete the manifest$manifestText, the cache ('$Destination') and its sidecar ('$SidecarPath') before rebuilding."
        }
        default {
            "If upstream replaced the file intentionally, remove BOTH the cache ('$Destination') and its sidecar ('$SidecarPath'), then rebuild to record a new baseline."
        }
    }
    return "Anchor: $anchor. $recovery"
}

# Download to Destination, reusing a valid cache. When -Sha256 is supplied the
# cache is validated and a mismatch is deleted and re-fetched, and the freshly
# downloaded bytes are verified before they are accepted. Without a hash the
# cache is trusted as-is (tool bootstrap / upstream-updated-in-place files).
#
# -Sidecar (used for app main-package downloads) adds a trust-on-first-use
# integrity anchor: a `<Destination>.sha256` file records the hash of the bytes
# first accepted. Later cache hits are checked against it, so an in-place
# upstream overwrite or a corrupted cache is detected instead of silently
# trusted. Explicit -Sha256 (config pin / GitHub asset digest) always wins.
function Invoke-Download {
    param(
        [string]$Url, [string]$Destination, [string]$Sha256,
        [switch]$Sidecar, [int]$TimeoutSec = 900,
        # Describes a supplied -Sha256 so a mismatch error gives recovery steps
        # that actually apply to this anchor (deleting cache cannot fix a pin).
        [ValidateSet('auto','config','github-digest','bundled-pin','tool-pin','manifest-sidecar')]
        [string]$ShaSource = 'auto',
        [string]$ManifestPath
    )
    $sidecarPath = "$Destination.sha256"
    $effective = $Sha256
    if (-not $effective -and $Sidecar -and (Test-Path -LiteralPath $sidecarPath)) {
        $effective = (Get-Content -LiteralPath $sidecarPath -Raw).Trim().ToLowerInvariant()
        if ($effective -match '^[0-9a-f]{64}$') {
            Write-Log "Using recorded SHA256 sidecar: $sidecarPath"
        } else {
            $effective = $null
            Write-Log "Ignoring malformed SHA256 sidecar: $sidecarPath" 'WARN'
        }
    }
    if (Test-Path -LiteralPath $Destination) {
        if ($effective) {
            if ((Get-FileHashSHA256 $Destination) -eq $effective) {
                Write-Log "Using cached download (hash verified): $Destination"
                return $Destination
            }
            $why = if ($Sha256) { 'expected SHA256' } else { 'recorded sidecar' }
            Write-Log "Cached file hash mismatch ($why), re-downloading: $Destination" 'WARN'
            Remove-Item $Destination -Force
        } else {
            Write-Log "Using cached download: $Destination"
            # No anchor yet: record one on first use so later reuse is checked.
            if ($Sidecar) {
                $actualCached = Get-FileHashSHA256 $Destination
                Write-Utf8NoBom $sidecarPath $actualCached
                Write-Log "Recorded SHA256 sidecar for cached file: $sidecarPath"
            }
            return $Destination
        }
    }
    New-Item -ItemType Directory -Path (Split-Path $Destination -Parent) -Force | Out-Null
    Write-Log "Downloading: $Url"
    $tmp = "$Destination.part"
    try {
        curl.exe -fL --retry 3 --retry-delay 2 --max-time $TimeoutSec -o $tmp $Url
        if ($LASTEXITCODE -ne 0) { throw "curl failed with exit $LASTEXITCODE" }
        $actual = Get-FileHashSHA256 $tmp
        if ($effective -and $actual -ne $effective) {
            $source = if ($Sha256) { if ($ShaSource -eq 'auto') { 'tool-pin' } else { $ShaSource } } else { 'sidecar' }
            $detail = Get-DownloadMismatchMessage -Source $source -Destination $Destination -SidecarPath $sidecarPath -ManifestPath $ManifestPath
            throw "SHA256 mismatch: got $actual expected $effective ($Url). $detail"
        }
        Move-Item $tmp $Destination -Force
        if ($Sidecar) {
            Write-Utf8NoBom $sidecarPath $actual
            Write-Log "Recorded SHA256 sidecar: $sidecarPath"
        }
    } catch {
        if (Test-Path $tmp) { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
        throw
    }
    return $Destination
}

function Get-GitHubLatestRelease {
    param([string]$Owner, [string]$Repo, [string]$TagPrefix)
    $headers = @{ 'User-Agent' = 'portable-apps-packager' }
    # Unauthenticated GitHub API is limited to 60 req/hour; 'all' can burn
    # that in one run. A token (env var, never stored in the repo) raises it
    # to 5000/hour. Optional: builds work without it.
    $token = $env:GITHUB_TOKEN
    if (-not $token) { $token = $env:GH_TOKEN }
    if ($token) { $headers['Authorization'] = "Bearer $token" }
    if ($TagPrefix) {
        # Monorepos (e.g. bitwarden/clients) publish several components under
        # distinct tag prefixes; /latest may point at a different component.
        # List releases and pick the newest one whose tag starts with the prefix.
        $url = "https://api.github.com/repos/$Owner/$Repo/releases?per_page=100"
        Write-Log "Querying GitHub API: $url (tag prefix '$TagPrefix')"
        $releases = Invoke-RestMethod -Uri $url -Headers $headers -TimeoutSec 60
        $release = $releases | Where-Object { $_.tag_name -like "$TagPrefix*" -and -not $_.draft -and -not $_.prerelease } | Select-Object -First 1
        if (-not $release) { throw "No GitHub release in $Owner/$Repo with tag prefix '$TagPrefix'" }
        return $release
    }
    $url = "https://api.github.com/repos/$Owner/$Repo/releases/latest"
    Write-Log "Querying GitHub API: $url"
    return Invoke-RestMethod -Uri $url -Headers $headers -TimeoutSec 60
}

# Fetch a web page as text. PowerShell 5.1 Invoke-WebRequest may return a byte[]
# for some content types, so normalize to UTF-8 string here.
function Invoke-WebText {
    param([string]$Uri, [int]$TimeoutSec = 60)
    $old = $ProgressPreference
    $ProgressPreference = 'SilentlyContinue'  # suppress Invoke-WebRequest progress noise
    try {
        $resp = Invoke-WebRequest -Uri $Uri -TimeoutSec $TimeoutSec -UseBasicParsing
        if ($resp.Content -is [byte[]]) { return [System.Text.Encoding]::UTF8.GetString($resp.Content) }
        return [string]$resp.Content
    } finally {
        $ProgressPreference = $old
    }
}

function Write-Utf8NoBom {
    param([string]$Path, [string]$Content)
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Content, $utf8)
}

function Write-Utf16LeBom {
    param([string]$Path, [string]$Content)
    $enc = New-Object System.Text.UnicodeEncoding($false, $true) # BOM
    [System.IO.File]::WriteAllText($Path, $Content, $enc)
}
