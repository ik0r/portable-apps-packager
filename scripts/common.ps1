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
function Read-AppConfig {
    param([string]$AppDir)
    $path = Join-Path $AppDir 'config.json'
    if (-not (Test-Path -LiteralPath $path)) { throw "Missing config: $path" }
    return Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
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

# Download a tool package to Destination and verify its SHA256. A cached file
# with a matching hash is reused; a mismatched cache is deleted and re-fetched.
function Get-VerifiedDownload {
    param([string]$Url, [string]$Destination, [string]$Sha256, [int]$TimeoutSec = 300)
    if (Test-Path -LiteralPath $Destination) {
        $h = Get-FileHashSHA256 $Destination
        if ($h -eq $Sha256) { Write-Log "Using cached download: $Destination"; return $Destination }
        Write-Log "Cached file hash mismatch, re-downloading: $Destination" 'WARN'
        Remove-Item $Destination -Force
    }
    New-Item -ItemType Directory -Path (Split-Path $Destination -Parent) -Force | Out-Null
    $tmp = "$Destination.part"
    try {
        Write-Log "Downloading: $Url"
        curl.exe -fL --retry 3 --retry-delay 2 --max-time $TimeoutSec -o $tmp $Url
        if ($LASTEXITCODE -ne 0) { throw "curl failed with exit $LASTEXITCODE" }
        $h = (Get-FileHash -Path $tmp -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($h -ne $Sha256) { throw "SHA256 mismatch: got $h expected $Sha256 ($Url)" }
        Move-Item $tmp $Destination -Force
    } catch {
        if (Test-Path $tmp) { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
        throw
    }
    return $Destination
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
    Get-VerifiedDownload -Url $bootUrl -Destination $boot -Sha256 $bootSha | Out-Null
    Get-VerifiedDownload -Url $pkgUrl  -Destination $pkg  -Sha256 $pkgSha  | Out-Null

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

function Invoke-Download {
    param([string]$Url, [string]$Destination, [int]$TimeoutSec = 900)
    if (Test-Path $Destination) {
        Write-Log "Using cached download: $Destination"
        return $Destination
    }
    New-Item -ItemType Directory -Path (Split-Path $Destination -Parent) -Force | Out-Null
    Write-Log "Downloading: $Url"
    $tmp = "$Destination.part"
    try {
        curl.exe -fL --retry 3 --retry-delay 2 --max-time $TimeoutSec -o $tmp $Url
        if ($LASTEXITCODE -ne 0) { throw "curl failed with exit $LASTEXITCODE" }
        Move-Item $tmp $Destination -Force
    } catch {
        if (Test-Path $tmp) { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
        throw
    }
    return $Destination
}

function Get-GitHubLatestRelease {
    param([string]$Owner, [string]$Repo, [string]$TagPrefix)
    $headers = @{ 'User-Agent' = 'portable-apps-packager' }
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
