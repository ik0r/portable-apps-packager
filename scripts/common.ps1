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
        SevenZip       = 'S:\PortableApps\PortableApps\7-ZipPortable\App\7-Zip64\7z.exe'
        LauncherTool   = Join-Path $root 'src\tools\launcher'
        InstallerTool  = Join-Path $root 'src\tools\installer'
        TemplateDir    = Join-Path $root 'src\tools\template\AppNamePortable'
    }
}

function Expand-Archive7z {
    param([string]$Archive, [string]$Destination)
    $tools = Get-ToolPaths
    if (-not (Test-Path $tools.SevenZip)) {
        throw "7-Zip not found at $($tools.SevenZip). Update SevenZip path in scripts/common.ps1"
    }
    New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    & $tools.SevenZip x -y "-o$Destination" $Archive | Out-Null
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
    param([string]$Owner, [string]$Repo)
    $url = "https://api.github.com/repos/$Owner/$Repo/releases/latest"
    Write-Log "Querying GitHub API: $url"
    $headers = @{ 'User-Agent' = 'portable-apps-packager' }
    $release = Invoke-RestMethod -Uri $url -Headers $headers -TimeoutSec 60
    return $release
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
