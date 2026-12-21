# Shared helpers for portable-apps-packager
# Requires PowerShell 5.1+

$ErrorActionPreference = 'Stop'

# Windows PowerShell 5.1's ConvertFrom-Json writes a top-level JSON array with
# -NoEnumerate, so `@(ConvertFrom-Json ...)` captures the WHOLE array as ONE
# element (its .id/.tag then enumerate all items). Assigning to a variable
# first and wrapping THAT in @() expands correctly. Use this helper for every
# top-level JSON array so the workflow behaves identically on 5.1 and 7+.
function ConvertFrom-JsonArray {
    param([string]$Json)
    if ([string]::IsNullOrWhiteSpace($Json)) { return @() }
    $parsed = ConvertFrom-Json -InputObject $Json
    if ($null -eq $parsed) { return @() }
    return @($parsed)
}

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
    Expand-ConfigDimensions -Config $cfg
    return $cfg
}

# Config is authored in three orthogonal dimensions:
#   version.probe  = github | urlYaml | urlHtml | fixed
#   bytes.source   = download | localArchive | localDir | archiveCache
#   shape.type     = archive | directory | singleFile
# The rest of the engine historically consumed a flat set of fields. This
# function is the ONE translation point: after it runs, every consumer reads
# the same flat fields regardless of how the config grouped them. Keeping the
# projection here (rather than at each call site) means the integrity/sidecar/
# manifest algorithms are written once against a stable internal shape.
function Expand-ConfigDimensions {
    param([object]$Config)

    $version = $Config.version
    $bytes = $Config.bytes
    $shape = $Config.shape
    if (-not $version -or -not $bytes -or -not $shape) {
        throw "$($Config.Id): config needs version / bytes / shape objects (run the 3D migration)"
    }

    # --- version dimension -> VersionSource + InstalledVersion ---
    # Resolve-VersionSource matches Type case-sensitively against the legacy
    # names, so map the lower-camel probe values back to those exact names.
    $probe = $version.probe
    $typeName = switch ($probe) {
        'github'   { 'GitHub' }
        'urlYaml'  { 'UrlYaml' }
        'urlHtml'  { 'UrlHtml' }
        'fixed'    { 'Manual' }
        default    { throw "$($Config.Id): unknown version.probe '$probe'" }
    }
    $vs = [ordered]@{ Type = $typeName }
    switch ($probe) {
        'github' {
            foreach ($k in @('Owner','Repo','AssetPattern','TagPrefix')) {
                if ($version.PSObject.Properties[$k]) { $vs[$k] = $version.$k }
            }
        }
        'urlYaml' {
            foreach ($k in @('VersionUrl','VersionRegex','DownloadUrlTemplate','FallbackUrlTemplate')) {
                if ($version.PSObject.Properties[$k]) { $vs[$k] = $version.$k }
            }
        }
        'urlHtml' {
            foreach ($k in @('VersionUrl','VersionRegex','DownloadUrlRegex','DownloadUrlTemplate')) {
                if ($version.PSObject.Properties[$k]) { $vs[$k] = $version.$k }
            }
        }
    }
    # PSCustomObject has no setter for new properties: Add-Member -Force is the
    # reliable way to project computed fields onto the deserialized config.
    function Set-Internal([object]$Obj, [string]$Name, $Value) {
        $Obj.PSObject.Properties.Remove($Name)
        $Obj | Add-Member -NotePropertyName $Name -NotePropertyValue $Value
    }
    Set-Internal $Config 'VersionSource' ([pscustomobject]$vs)
    if ($version.PSObject.Properties['installed']) { Set-Internal $Config 'InstalledVersion' ([string]$version.installed) }
    $packageOverride = if ($version.PSObject.Properties['packageOverride']) { [string]$version.packageOverride } else { '' }
    Set-Internal $Config 'PackageVersionOverride' $packageOverride

    # --- bytes dimension -> download URL / pin / local source / cache ---
    $url = if ($bytes.PSObject.Properties['url']) { [string]$bytes.url } else { '' }
    $pin = if ($bytes.PSObject.Properties['sha256']) { [string]$bytes.sha256 } else { '' }
    Set-Internal $Config 'CurrentDownloadUrl' $url
    Set-Internal $Config 'ExpectedSha256' $pin
    Set-Internal $Config 'LocalSourceArchive' ''
    Set-Internal $Config 'LocalSourceDir' ''
    Set-Internal $Config 'ArchiveCachePath' ''
    switch ($bytes.source) {
        'download'     { }
        'archiveCache' {
            $cachePath = if ($bytes.PSObject.Properties['path']) { [string]$bytes.path } else { '' }
            Set-Internal $Config 'ArchiveCachePath' $cachePath
        }
        'localArchive' { Set-Internal $Config 'LocalSourceArchive' ([string]$bytes.path) }
        'localDir'     { Set-Internal $Config 'LocalSourceDir' ([string]$bytes.path) }
        default { throw "$($Config.Id): unknown bytes.source '$($bytes.source)'" }
    }

    # --- shape dimension -> main exe / extraction / single-file ---
    if ($shape.PSObject.Properties['mainExe']) { Set-Internal $Config 'MainExe' ([string]$shape.mainExe) }
    $pattern = if ($shape.PSObject.Properties['mainExePattern']) { [string]$shape.mainExePattern } else { '' }
    $launcher = if ($shape.PSObject.Properties['launcherExe']) { [string]$shape.launcherExe } else { '' }
    $root = if ($shape.PSObject.Properties['archiveRoot']) { [string]$shape.archiveRoot } else { 'auto' }
    Set-Internal $Config 'MainExePattern' $pattern
    Set-Internal $Config 'LauncherExe' $launcher
    Set-Internal $Config 'ArchiveRoot' $root
    Set-Internal $Config 'SingleFileExe' ([string]$shape.type -eq 'singleFile')

    # Remember the authored 3D shape for manifest provenance without changing
    # algorithms: manifest can now name the real dimension values.
    $dimPath = if ($bytes.PSObject.Properties['path']) { [string]$bytes.path } else { '' }
    $normalizedDimPath = $dimPath -replace '/', '\'
    $tracked = switch ([string]$bytes.source) {
        'localArchive' { $true }
        'localDir'     { $true }
        'archiveCache' { $normalizedDimPath -ne '' -and $normalizedDimPath -notmatch '^downloads\\' }
        default        { $false }
    }
    Set-Internal $Config '_dims' ([pscustomobject]@{
        probe = $probe
        source = [string]$bytes.source
        tracked = $tracked
        shape = [string]$shape.type
    })
}

# Validate config so a typo (e.g. DataDirectoris) fails loudly instead of
# silently producing a package with no data mapping. Unknown keys are only a
# WARN: underscore-prefixed keys are documentation notes and future fields
# should not break older checkouts. Required/enum mistakes are hard errors.
function Assert-AppConfig {
    param([object]$Config, [string]$Path)
    $label = Split-Path $Path -Parent | Split-Path -Leaf
    $errors = @()

    foreach ($req in @('Id', 'Name', 'AppDirName', 'Category', 'License', 'version', 'bytes', 'shape')) {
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
    if ($Config.SplashTime -and [string]$Config.SplashTime -notmatch '^\d+$') {
        $errors += "SplashTime '$($Config.SplashTime)' must be a positive integer of milliseconds"
    }

    # --- three-dimensional schema validation ---
    $version = $Config.version
    $bytes = $Config.bytes
    $shape = $Config.shape
    $probes = @('github','urlYaml','urlHtml','fixed')
    $sources = @('download','archiveCache','localArchive','localDir')
    $shapes = @('archive','directory','singleFile')

    if ($version -and -not $version.probe) {
        $errors += "version.probe is required"
    } elseif ($version -and $probes -notcontains $version.probe) {
        $errors += "version.probe '$($version.probe)' must be one of: $($probes -join ', ')"
    }
    if ($version -and -not $version.installed) {
        $errors += "version.installed is required"
    }
    if ($bytes -and -not $bytes.source) {
        $errors += "bytes.source is required"
    } elseif ($bytes -and $sources -notcontains $bytes.source) {
        $errors += "bytes.source '$($bytes.source)' must be one of: $($sources -join ', ')"
    }
    if ($shape -and -not $shape.type) {
        $errors += "shape.type is required"
    } elseif ($shape -and $shapes -notcontains $shape.type) {
        $errors += "shape.type '$($shape.type)' must be one of: $($shapes -join ', ')"
    }
    if ($shape -and -not $shape.mainExe) {
        $errors += "shape.mainExe is required"
    }
    # (bytes.source, shape.type) must agree. The build engine derives unpack/
    # copy behavior from bytes.source, so a mismatched shape.type would be a
    # silent no-op (e.g. localDir + archive is still copied as a directory).
    # Reject impossible combinations at config load instead of documenting them
    # as if the shape dimension drove behavior.
    if ($bytes -and $shape -and $bytes.source -and $shape.type) {
        $shapeForSource = switch ($bytes.source) {
            'localDir'     { @('directory') }
            # A git-tracked ZIP is always unpacked by LocalSourceArchive; the
            # singleFile path only exists for downloaded bytes. Accepting
            # singleFile here would pass validation but silently unpack instead.
            'localArchive' { @('archive') }
            default        { @('archive','singleFile') }   # archiveCache / download
        }
        if ($shapeForSource -notcontains $shape.type) {
            $errors += "bytes.source '$($bytes.source)' is incompatible with shape.type '$($shape.type)' (expected: $($shapeForSource -join ' or '))"
        }
    }

    # Probe-specific required fields.
    if ($version -and $version.probe -eq 'github' -and
        (-not $version.Owner -or -not $version.Repo -or -not $version.AssetPattern)) {
        $errors += "version.probe github requires Owner, Repo and AssetPattern"
    }
    if ($version -and $version.probe -eq 'urlYaml' -and
        (-not $version.VersionUrl -or -not $version.VersionRegex -or -not $version.DownloadUrlTemplate)) {
        $errors += "version.probe urlYaml requires VersionUrl, VersionRegex and DownloadUrlTemplate"
    }
    if ($version -and $version.probe -eq 'urlHtml') {
        if (-not $version.VersionUrl -or -not $version.VersionRegex) {
            $errors += "version.probe urlHtml requires VersionUrl and VersionRegex"
        }
        if (-not $version.DownloadUrlRegex -and -not $version.DownloadUrlTemplate) {
            $errors += "version.probe urlHtml requires DownloadUrlRegex or DownloadUrlTemplate"
        }
    }
    # Online probes need a byte source that can actually fetch: download or
    # archiveCache. A fixed probe pairs with a local/ cached source.
    if ($version -and $version.probe -in @('github','urlYaml','urlHtml') -and
        $bytes -and $bytes.source -notin @('download','archiveCache')) {
        $errors += "online version.probe requires bytes.source download or archiveCache"
    }
    # Online probes resolve the real download URL at build time; bytes.url is
    # only a fallback when the probe cannot produce one (fixed probe + cache).
    $probeHasUrl = $false
    if ($version) {
        switch ($version.probe) {
            'github'  { $probeHasUrl = [bool]$version.AssetPattern }
            'urlYaml' { $probeHasUrl = [bool]$version.DownloadUrlTemplate }
            'urlHtml' { $probeHasUrl = [bool]($version.DownloadUrlRegex -or $version.DownloadUrlTemplate) }
        }
    }
    if ($bytes -and $bytes.source -eq 'archiveCache' -and -not $bytes.url -and -not $probeHasUrl) {
        $errors += "bytes.source archiveCache requires bytes.url when version.probe does not provide a download URL"
    }
    if ($bytes -and $bytes.source -eq 'archiveCache' -and -not $bytes.path) {
        $errors += "bytes.source archiveCache requires bytes.path"
    }
    # Stale-cache cleanup matches versioned caches by filename only. A
    # {version} in a parent directory segment would never be cleaned up, so
    # reject it here rather than silently accumulate old version directories.
    if ($bytes -and $bytes.source -eq 'archiveCache' -and $bytes.path -and
        $bytes.path -match '\{version\}' -and
        (Split-Path -Leaf ($bytes.path -replace '/', '\')) -notmatch '\{version\}') {
        $errors += "bytes.path {version} must be in the filename segment (stale-cache cleanup matches by filename only)"
    }
    if ($bytes -and $bytes.source -in @('localArchive','localDir') -and -not $bytes.path) {
        $errors += "bytes.source $($bytes.source) requires bytes.path"
    }
    # Fail at config load instead of surfacing a confusing "SHA256 mismatch".
    if ($bytes -and $bytes.PSObject.Properties['sha256'] -and $bytes.sha256 -and
        $bytes.sha256 -notmatch '^[0-9a-fA-F]{64}$') {
        $errors += "bytes.sha256 must be 64 hex characters or empty"
    }
    # A single-file pin can only describe a single archive's bytes. localDir
    # sources are hashed as a directory tree (Get-DirectoryTreeSha256), so a
    # bytes.sha256 there would be silently ignored. Reject it explicitly rather
    # than let a "pinned" localDir lull maintainers into a false sense of safety.
    if ($bytes -and $bytes.source -eq 'localDir' -and $bytes.sha256) {
        $errors += "bytes.sha256 is not supported for localDir (tree hash is recorded automatically); use localArchive to pin a single ZIP"
    }

    if ($errors.Count -gt 0) {
        throw "Invalid config $Path for '$label': $($errors -join '; ')"
    }

    # Spell-check known keys against the schema; unknown non-note keys are a
    # warning so a single-character typo is visible without blocking builds.
    $known = @('Id','Name','Publisher','Homepage','Category','Description','Language','License',
        'version','bytes','shape',
        'AppDirName','CommandLineArguments','WorkingDirectory','BundledFiles',
        'DataFiles','DataDirectories','ExternalDataDirectories','SeedDataFiles',
        'RunAsAdmin','ExcludePaths')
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
    # Extract digits: "v1.2.3" / "1.10.0" / "5, 53, 0, 0" (PE FileVersion)
    # all become dotted numeric form. Comma-separated PE versions otherwise
    # stopped at the first number ("5"), which silently hid real upgrades.
    $m = [regex]::Match($Version, '\d+(?:\s*[,.]\s*\d+)*')
    if (-not $m.Success) { throw "Cannot parse version from '$Version'" }
    $v = $m.Value -replace '\s*,\s*', '.' -replace '\s+', ''
    return $v
}

function ConvertTo-PackageVersion {
    param([string]$Version)
    $v = Get-SemVer $Version
    $parts = $v.Split('.')
    while ($parts.Count -lt 4) { $parts += '0' }
    if ($parts.Count -gt 4) { $parts = $parts[0..3] }
    return ($parts -join '.')
}

# Normalize the byte-anchor origin into the manifest's documented enum.
# Invoke-Download always records a sidecar for app main packages, so a byte
# source with no config pin / API digest is first-seen TOFU ("sidecar"). The
# other values (config / github-digest / manifest-sidecar) pass through as the
# real anchor. Kept as a pure function so build and tests share one mapping.
function Resolve-HashOrigin {
    param([string]$ExpectedShaSource)
    if (-not $ExpectedShaSource -or $ExpectedShaSource -eq 'none') { return 'sidecar' }
    return $ExpectedShaSource
}

# Numeric dotted version comparison, tolerant of tags like "2.4-rc07".
# Moved here from check.ps1 so the version check shares one implementation.
function Compare-Version {
    param([string]$A, [string]$B)
    try { return ([version](Get-SemVer $A)) -gt ([version](Get-SemVer $B)) } catch { return $false }
}

# Sortable form of an arbitrary upstream version string. Shared by check.ps1
# (README merge) and sync-and-commit.ps1 (manifest selection).
function Get-VersionSortKey {
    param([string]$Version)
    try { return [version](ConvertTo-PackageVersion $Version) } catch { return [version]'0.0.0.0' }
}

# Resolve the persistent cache path for an online app's downloaded bytes.
# - ArchiveCachePath starting with "downloads\" lives under the repo's
#   gitignored downloads\ tree (not tracked).
# - Any other relative path lives under the app directory (usually files\,
#   git-tracked). An empty path defaults to downloads\<url leaf>, also untracked.
# - "{version}" in the path is replaced with the resolved version, so a cache
#   is keyed by version: a new release fetches fresh bytes instead of reusing a
#   stale file from a fixed-name URL.
# Returns @{ Path; Tracked; Versioned; Template } so build can report provenance
# and remove stale versioned caches after an upgrade.
function Get-AppArchiveCachePath {
    param([object]$Config, [string]$AppDir, [object]$Tools, [string]$Version)
    $configured = [string]$Config.ArchiveCachePath
    $versioned = $configured -match '\{version\}'
    if (-not $configured) {
        $leaf = Split-Path ([string]$Config.CurrentDownloadUrl) -Leaf
        if (-not $leaf) { throw "Cannot derive cache filename from '$($Config.CurrentDownloadUrl)'" }
        return @{ Path = (Join-Path $Tools.DownloadsDir $leaf); Tracked = $false; Versioned = $false; Template = '' }
    }
    $normalized = $configured -replace '/', '\'
    $expanded = if ($versioned) { $normalized -replace '\{version\}', $Version } else { $normalized }
    if ($normalized -match '^downloads\\(.+)$') {
        return @{ Path = (Join-Path $Tools.Root $expanded); Tracked = $false; Versioned = $versioned; Template = $normalized }
    }
    return @{ Path = (Join-Path $AppDir $expanded); Tracked = $true; Versioned = $versioned; Template = $normalized }
}

# Regex for files produced by a version-keyed cache template (plus sidecars).
# Shared by cache cleanup and by fingerprinting, so "which files are build-time
# generated caches" has exactly one definition.
function Get-VersionedCacheFileNamePattern {
    param([string]$Template)
    if (-not $Template -or $Template -notmatch '\{version\}') { return $null }
    $leaf = Split-Path -Leaf ($Template -replace '/', '\')
    # Split on the literal {version} token, escape each side, then join with a
    # version-like token pattern. Avoids relying on [regex]::Escape's handling
    # of braces (it escapes '{' but not '}', which makes a post-escape replace
    # of '\{version\}' fragile).
    $parts = $leaf -split '\{version\}', 2
    $pattern = '^' + [regex]::Escape($parts[0]) + '[0-9][0-9A-Za-z._-]*'
    if ($parts.Count -gt 1) { $pattern += [regex]::Escape($parts[1]) }
    return $pattern + '(\.sha256)?$'
}

# After a versioned cache write, delete sibling caches of other versions so
# only the current one remains (user choice: keep repo small, no rollback copies).
# Matches the literal template with {version} replaced by a version-like token.
function Remove-StaleVersionCaches {
    param([object]$Cache, [string]$KeepPath)
    if (-not $Cache.Versioned -or -not $Cache.Template) { return }
    $dir = Split-Path -Parent $Cache.Path
    if (-not (Test-Path -LiteralPath $dir)) { return }
    $pattern = Get-VersionedCacheFileNamePattern -Template $Cache.Template
    if (-not $pattern) { return }
    # Protect the current cache AND its sidecar: the sidecar records the hash
    # anchor for the bytes we just fetched, so deleting it would silently turn
    # the next run into a first-seen (TOFU) cache again.
    $keepSidecar = "$KeepPath.sha256"
    foreach ($f in (Get-ChildItem -LiteralPath $dir -File)) {
        if ($f.FullName -eq $KeepPath -or $f.FullName -eq $keepSidecar) { continue }
        if ($f.Name -match $pattern) {
            Remove-Item -LiteralPath $f.FullName -Force
            Write-Log "Removed stale versioned cache: $($f.FullName)"
        }
    }
}


# After a successful build of AppId@KeepVersion, delete build manifests and
# paired installers of the SAME app with a strictly older version. This keeps
# the git-tracked output\ tree at one version per app; the GitHub Releases are
# the historical record. appId/version are read from manifest CONTENT, not the
# filename, so a renamed file cannot be misclassified. Only strictly older
# versions are pruned: rebuilding an old version must never erase a newer one.
# Unreadable manifests are skipped (conservative). Returns the removed names.
function Remove-StaleVersionArtifacts {
    param(
        [string]$OutputDir,
        [string]$AppId,
        [string]$KeepVersion
    )
    if (-not $OutputDir -or -not $AppId -or -not $KeepVersion) { return @() }
    if (-not (Test-Path -LiteralPath $OutputDir)) { return @() }
    $removed = @()
    $manifests = @(Get-ChildItem -LiteralPath $OutputDir -File -Filter '*.paf.exe.manifest.json' -ErrorAction SilentlyContinue)
    foreach ($mf in $manifests) {
        $recordedAppId = $null
        $recordedVersion = $null
        try {
            $obj = Get-Content -LiteralPath $mf.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
            $recordedAppId = [string]$obj.appId
            $recordedVersion = [string]$obj.version
        } catch {
            Write-Log "Skipping unreadable manifest $($mf.Name): $_" 'WARN'
            continue
        }
        if ($recordedAppId -ne $AppId) { continue }
        if ($recordedVersion -eq $KeepVersion) { continue }
        if (-not (Compare-Version -A $KeepVersion -B $recordedVersion)) {
            Write-Log "Keeping newer manifest $($mf.Name) (keep=$KeepVersion found=$recordedVersion)" 'WARN'
            continue
        }
        # Derive the installer path from the manifest filename so the pair
        # always matches, even if the manifest content was edited by hand.
        $pkg = $mf.FullName -replace '\.manifest\.json$', ''
        Remove-Item -LiteralPath $mf.FullName -Force
        $removed += $mf.Name
        if (Test-Path -LiteralPath $pkg) {
            Remove-Item -LiteralPath $pkg -Force
            $removed += (Split-Path $pkg -Leaf)
        }
        Write-Log "Removed stale older artifact: $($mf.Name) (kept $AppId $KeepVersion)"
    }
    return $removed
}


# Replace the value of one top-level JSON property by line, leaving every
# other byte (including _note/_notes prose that mentions the field) intact.
# Used by check.ps1 -MarkInstalled to update version.installed in place.
function Set-ConfigJsonProperty {
    param([string]$Path, [string]$Property, [string]$Value)
    if (-not (Test-Path -LiteralPath $Path)) { throw "Config not found: $Path" }
    $text = [System.IO.File]::ReadAllText($Path, (New-Object System.Text.UTF8Encoding($false)))
    # Anchor to a JSON property boundary: the property name must be preceded
    # by { or , (optionally with whitespace/newlines), so a note string that
    # merely mentions the name is never mistaken for the real property. This
    # also matches nested 3D fields written on one line (e.g.
    # "version": { "probe": "fixed", "installed": "1.0.0" }).
    $esc = [regex]::Escape($Property)
    $pattern = '([{,]\s*"' + $esc + '"\s*:\s*")[^"]*(")'
    if (-not [regex]::IsMatch($text, $pattern)) { throw "$Property field not found in $Path" }
    # Instance overload: Replace(input, evaluator, 1) really means "at most one".
    $rx = [regex]::new($pattern)
    $newText = $rx.Replace($text, { param($m) $m.Groups[1].Value + $Value + $m.Groups[2].Value }, 1)
    if ($newText -eq $text) { Write-Log "$Property already $Value in $Path"; return }
    Write-Utf8NoBom $Path $newText
    Write-Log "$Property in $(Split-Path $Path -Leaf) set to $Value" 'OK'
}

function Get-FileHashSHA256 {
    param([string]$Path)
    return (Get-FileHash -Path $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

# Verify a git-tracked source archive against its optional config pin. Local
# sources skip Invoke-Download, so without this check bytes.sha256 would be a
# decorative field: a replaced/corrupted ZIP would still be built silently.
# Returns the actual lowercase hash so callers can use it as the source hash.
function Assert-ArchiveSha256Pin {
    param([string]$Archive, [string]$ExpectedSha256, [string]$Label = 'Archive')
    $actual = Get-FileHashSHA256 $Archive
    if ($ExpectedSha256 -and $actual -ne $ExpectedSha256) {
        throw "$Label SHA256 mismatch for $Archive : expected $ExpectedSha256 (from config.json bytes.sha256), got $actual. The git-tracked ZIP may have been replaced or corrupted; restore the pinned bytes or update bytes.sha256 intentionally."
    }
    return $actual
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
    param([string]$Path, [string]$ExcludePattern = '')
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return $null }
    $root = (Resolve-Path -LiteralPath $Path).Path
    $entries = [System.Collections.Generic.List[string]]::new()
    Get-ChildItem -LiteralPath $root -Recurse -File -Force | Where-Object {
        $_.Name -ne '.gitkeep' -and (-not $ExcludePattern -or $_.Name -notmatch $ExcludePattern)
    } | ForEach-Object {
        $rel = $_.FullName.Substring($root.Length).TrimStart('\', '/').Replace('\', '/')
        $entries.Add("$rel`t$(Get-FileHashSHA256 $_.FullName)")
    }
    $arr = $entries.ToArray()
    [Array]::Sort($arr, [System.StringComparer]::Ordinal)
    return Get-TextSha256 -Text ($arr -join "`n")
}

# Git tag names reject spaces and several punctuation characters. Keep Ids and
# versions readable while staying a valid ref.
function ConvertTo-TagToken {
    param([string]$Value)
    $t = [string]$Value -replace '[^A-Za-z0-9._-]', '-'
    $t = $t -replace '-{2,}', '-'
    $t = $t.Trim('-', '.')
    if (-not $t) { $t = 'x' }
    return $t
}

# Every repo-side input that can change THIS app's .paf.exe bytes, as a stable
# ordered map. Shared by detect.ps1 (Release tag fingerprint) and the unit
# tests. `version.installed` is normalized away: CI writes it back after each
# build, so hashing the raw value would invalidate a tag immediately after the
# build that created it.
#
# `files\` is included unconditionally: localDir/localArchive/git-tracked
# archiveCache apps take their program bytes directly from that directory, so
# a language-file or ZIP swap there MUST produce a new tag.
function Get-AppInputHashes {
    param([string]$AppDir)

    $cfgPath = Join-Path $AppDir 'config.json'
    $text = [System.IO.File]::ReadAllText($cfgPath, (New-Object System.Text.UTF8Encoding($false)))
    $normalized = [regex]::Replace($text, '("installed"\s*:\s*")[^"]*(")', '$1$2')

    $parts = [ordered]@{}
    $parts['config'] = Get-TextSha256 -Text $normalized

    # A version-keyed tracked archiveCache (e.g. files\hashmyfiles-{version}.zip)
    # is a BUILD-TIME GENERATED artifact: build downloads the new version and
    # deletes the old one, but detect runs on the pre-download checkout. Hashing
    # those files would make the tag differ from the manifest (and could loop
    # forever if sync cannot commit them). The version itself is already in the
    # tag, so exclude the cache template (and its sidecar) from files\ here.
    $filesExclude = $null
    try {
        $cfgObj = $text | ConvertFrom-Json
        if ($cfgObj.bytes.source -eq 'archiveCache') {
            $tpl = [string]$cfgObj.bytes.path
            if ($tpl -match '\{version\}' -and $tpl -notmatch '^downloads\\') {
                $filesExclude = Get-VersionedCacheFileNamePattern -Template $tpl
            }
        }
    } catch { }
    foreach ($sub in @('resources', 'icons', 'hooks', 'files')) {
        $parts[$sub] = Get-DirectoryTreeSha256 -Path (Join-Path $AppDir $sub) `
            -ExcludePattern $(if ($sub -eq 'files') { $filesExclude } else { '' })
    }

    # Shared build engine. A change here can change every package, so it is
    # part of every app's fingerprint (same cascade as the reference repo
    # rebuilding all images when its shared agent changes).
    $shared = @(
        'build.ps1', 'common.ps1', 'verify.ps1', 'check.ps1',
        'bootstrap.ps1', 'gh-helpers.ps1', 'generate_splash.py',
        'assets/paf_logo.png', 'clean.ps1'
    )
    $sb = New-Object System.Text.StringBuilder
    foreach ($rel in $shared) {
        $p = Join-Path $PSScriptRoot ($rel -replace '/', '\')
        if (Test-Path -LiteralPath $p) {
            [void]$sb.AppendLine("$rel`t$(Get-FileHashSHA256 $p)")
        }
    }
    foreach ($spec in (Get-BootstrapToolSpecs)) {
        [void]$sb.AppendLine("tool:$($spec.Name)`t$($spec.Sha)`t$($spec.File)")
    }
    $parts['engine'] = Get-TextSha256 -Text $sb.ToString()
    return $parts
}

# One-line stable fingerprint of Get-AppInputHashes, used in Release tags and
# recorded in every build manifest so a later run can tell whether the repo's
# manifest belongs to the same inputs as the published Release.
function Get-InputHashFingerprint {
    param([object]$InputHashes)
    $canonical = (@($InputHashes.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join "`n")
    return Get-TextSha256 -Text $canonical
}

function Get-AppBuildFingerprint {
    param([string]$AppDir)
    return Get-InputHashFingerprint -InputHashes (Get-AppInputHashes -AppDir $AppDir)
}

# Pure decision used by detect.ps1. Keeping it separate makes the `-Force`
# main path testable without network or gh: Force rebuilds even an app whose
# Release exists and whose repo state is already current.
function Get-AppDecision {
    param([bool]$ReleaseExists, [bool]$NeedsSync, [bool]$Force)
    if ($Force) { return 'build' }
    if (-not $ReleaseExists) { return 'build' }
    if ($NeedsSync) { return 'sync' }
    return 'skip'
}

# Pick one authoritative manifest per appId. A version upgrade leaves BOTH the
# previously committed manifest and the newly downloaded one in output\, so
# callers must not assume one file per app. Same rule as check.ps1's README
# merge: highest version wins, LastWriteTime breaks ties.
function Get-LatestManifestByApp {
    param(
        [string]$Path,
        [string[]]$AllowedIds = @()
    )
    $result = @{}
    if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Container)) { return $result }
    $allowed = @($AllowedIds | ForEach-Object { ([string]$_).ToLowerInvariant() })
    $groups = @{}
    foreach ($m in @(Get-ChildItem -LiteralPath $Path -Filter '*.paf.exe.manifest.json' -File)) {
        try {
            $mf = Get-Content -LiteralPath $m.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
        } catch {
            Write-Log "Skipping unreadable manifest $($m.Name): $_" 'WARN'
            continue
        }
        $id = [string]$mf.appId
        $version = [string]$mf.version
        if (-not $id -or -not $version) {
            Write-Log "Skipping manifest $($m.Name): missing appId/version" 'WARN'
            continue
        }
        if ($allowed.Count -gt 0 -and $allowed -notcontains $id.ToLowerInvariant()) { continue }
        if (-not $mf.packageSha256 -or -not $mf.packageFile) {
            Write-Log "Manifest $($m.Name) lacks packageSha256/packageFile; skipping" 'WARN'
            continue
        }
        if (-not $groups.ContainsKey($id)) { $groups[$id] = @() }
        $groups[$id] += [pscustomobject]@{
            Id = $id; Version = $version; Manifest = $mf; File = $m; LastWriteTime = $m.LastWriteTime
        }
    }
    foreach ($kv in $groups.GetEnumerator()) {
        $winner = @($kv.Value | Sort-Object -Property @(
            @{ Expression = { Get-VersionSortKey $_.Version }; Descending = $true },
            @{ Expression = { $_.LastWriteTime }; Descending = $true }
        ) | Select-Object -First 1)[0]
        if ($kv.Value.Count -gt 1) {
            Write-Log "Multiple manifests for $($kv.Key); keeping $($winner.File.Name) ($($winner.Version))" 'WARN'
        }
        $result[$kv.Key] = $winner
    }
    return $result
}

# A legacy Release manifest has no buildFingerprint. Syncing it again can never
# make the repo current (the authoritative manifest stays legacy), so detect
# must turn that case into a BUILD instead of an endless SYNC-ONLY.
function Test-AppManifestHasFingerprint {
    param([object]$Config, [string]$Version, [string]$OutputDir)
    $mfPath = Join-Path $OutputDir "$($Config.Id)_$Version.paf.exe.manifest.json"
    if (-not (Test-Path -LiteralPath $mfPath)) { return $false }
    try { $mf = Get-Content -LiteralPath $mfPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { return $false }
    return [bool]($mf.PSObject.Properties['buildFingerprint'] -and [string]$mf.buildFingerprint)
}

# Remove manifests of the same app that are NOT the one downloaded this run.
# Needed for upstream version rollbacks: "highest version wins" would otherwise
# keep the older, higher-numbered manifest from the checkout.
function Remove-OtherManifests {
    param([string]$OutputDir, [string]$AppId, [string]$KeepFileName)
    if (-not $OutputDir -or -not $AppId -or -not $KeepFileName) { return @() }
    if (-not (Test-Path -LiteralPath $OutputDir -PathType Container)) { return @() }
    $removed = @()
    foreach ($mf in @(Get-ChildItem -LiteralPath $OutputDir -Filter '*.paf.exe.manifest.json' -File)) {
        if ($mf.Name -eq $KeepFileName) { continue }
        try {
            $obj = Get-Content -LiteralPath $mf.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
        } catch { continue }
        if ([string]$obj.appId -ne $AppId) { continue }
        Remove-Item -LiteralPath $mf.FullName -Force
        $removed += $mf.Name
    }
    return $removed
}

# Re-materialize a git-tracked, version-keyed archiveCache from the authoritative
# Release manifest. build.ps1 downloads/deletes these files on its OWN runner,
# so the sync runner must bring them back from upstream and commit them; without
# this, main keeps the old version's ZIP while config/manifest point at the new
# one. Files are small (the two current apps are <100 KB) and the hash comes
# from the manifest, so no Actions artifact quota is consumed.
#
# Returns REPO-RELATIVE paths (forward slashes) of files actually changed, so
# the caller stages exactly those instead of a blanket 'apps/*/files/*' that
# would also sweep in hand-maintained fixed source inputs of unrelated apps.
function Restore-TrackedArchiveCache {
    param([object]$Config, [string]$Version, [object]$Manifest, [object]$Tools)
    if (-not $Config.ArchiveCachePath -or $Config.ArchiveCachePath -notmatch '\{version\}') { return @() }
    $appDir = Join-Path $Tools.AppsDir ([string]$Config.AppDirName)
    $cache = Get-AppArchiveCachePath -Config $Config -AppDir $appDir -Tools $Tools -Version $Version
    if (-not $cache.Tracked -or -not $cache.Versioned) { return @() }
    $url = if ($Manifest.PSObject.Properties['upstreamUrl']) { [string]$Manifest.upstreamUrl } else { '' }
    $sha = if ($Manifest.PSObject.Properties['upstreamSha256']) { [string]$Manifest.upstreamSha256 } else { '' }
    if (-not $url -or $sha -notmatch '^[0-9a-fA-F]{64}$') {
        Write-Log "$($Config.Id): manifest lacks upstreamUrl/upstreamSha256; cannot restore tracked cache" 'WARN'
        return @()
    }
    $dir = Split-Path -Parent $cache.Path
    $before = @{}
    if (Test-Path -LiteralPath $dir -PathType Container) {
        foreach ($f in (Get-ChildItem -LiteralPath $dir -File)) { $before[$f.FullName] = Get-FileHashSHA256 $f.FullName }
    }
    $collectChanges = {
        $result = @()
        if (Test-Path -LiteralPath $dir -PathType Container) {
            foreach ($f in (Get-ChildItem -LiteralPath $dir -File)) {
                $h = Get-FileHashSHA256 $f.FullName
                if (-not $before.ContainsKey($f.FullName) -or $before[$f.FullName] -ne $h) {
                    $result += $f.FullName.Substring($Tools.Root.Length).TrimStart('\', '/').Replace('\', '/')
                }
            }
        }
        foreach ($old in @($before.Keys | Where-Object { -not (Test-Path -LiteralPath $_) })) {
            $result += $old.Substring($Tools.Root.Length).TrimStart('\', '/').Replace('\', '/')
        }
        return @($result | Sort-Object -Unique)
    }
    try {
        Invoke-Download -Url $url -Destination $cache.Path -Sha256 $sha -Sidecar -ShaSource 'manifest-sidecar' | Out-Null
        Remove-StaleVersionCaches -Cache $cache -KeepPath $cache.Path
    } catch {
        # A fixed upstream URL can be overwritten by a newer publisher release
        # after this manifest was built. The manifest SHA catches that drift;
        # skip this restore instead of failing the whole sync job. The next
        # normal build re-probes the version and rewrites the cache on its own
        # runner, so nothing is permanently stuck. Report any deletions that
        # Invoke-Download already made so git can stage them.
        Write-Log "$($Config.Id): tracked cache restore skipped (upstream bytes no longer match manifest): $_" 'WARN'
    }
    return @(& $collectChanges)
}

# True when a Release exists but the repo has not caught up with it: a version
# bump not written back, a missing manifest, or inputs that differ from the
# last successful build. Lets detect.ps1 schedule a SYNC-ONLY pass after a
# partial build/sync failure instead of deadlocking on an existing tag.
function Test-AppNeedsSync {
    param([object]$Config, [string]$Version, [object]$InputHashes, [string]$OutputDir)
    if ([string]$Config.InstalledVersion -ne $Version) { return $true }
    $mfPath = Join-Path $OutputDir "$($Config.Id)_$Version.paf.exe.manifest.json"
    if (-not (Test-Path -LiteralPath $mfPath)) { return $true }
    try {
        $mf = Get-Content -LiteralPath $mfPath -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch { return $true }
    if ($mf.appId -ne $Config.Id -or $mf.version -ne $Version) { return $true }

    # buildFingerprint is the single source of truth: it covers config (minus
    # the CI-written installed value), resources/icons/hooks/files (with the
    # versioned-archiveCache exclusion), the shared build engine and the
    # toolchain pins. buildInputsSha256 stays in manifests as provenance only.
    #
    # Comparing those four directory hashes here was wrong twice over: the
    # lookup used 'resourcesSha256'-style keys that Get-AppInputHashes never
    # returns, so every real manifest was judged stale and detect could never
    # reach SKIP; and filesSha256 was recorded by build.ps1 from the full files\
    # tree while the fingerprint excludes version-keyed caches. One aligned
    # fingerprint removes both disagreement paths.
    # A manifest produced before the field existed is treated as stale once,
    # so legacy manifests get one self-healing sync-only repair.
    $recorded = if ($mf.PSObject.Properties['buildFingerprint']) { [string]$mf.buildFingerprint } else { '' }
    if (-not $recorded -or $recorded -ne (Get-InputHashFingerprint -InputHashes $InputHashes)) { return $true }
    return $false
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
