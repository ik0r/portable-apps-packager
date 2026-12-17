<#
.SYNOPSIS
  Import real application icons from an EXE's icon resources into apps\<name>\icons\.
.DESCRIPTION
  Uses 7-Zip to extract .rsrc\ICON\* frames from a Windows EXE, IrfanView to
  produce the PNG sizes PortableApps needs, and builds a multi-size appicon.ico.
  Result goes to apps\<name>\icons\ (consumed by build.ps1).

  WinBox/WindTerm resources are single-image ICO frames (DIB payload); the 256px
  frame is a PNG. MobaXterm mixes both. This script handles both layouts.
.PARAMETER Name
  App folder name under apps\, e.g. winbox.
.PARAMETER Exe
  Path to the source EXE containing icon resources.
#>
param(
    [Parameter(Mandatory = $true)][string]$Name,
    [Parameter(Mandatory = $true)][string]$Exe
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')
$tools = Get-ToolPaths

# IrfanView is fetched on demand from the official ZIP and cached in the repo.
$ivVersion = '4.76'
$ivUrl = 'https://www.irfanview.info/files/iview476_x64.zip'
$ivSha256 = '37f10e9c6ecfeba3d5c0f16cc6f07bdda4ffdf85069613d25ec51f8e4733a9eb'
$ivZip = Join-Path $tools.DownloadsDir 'iview476_x64.zip'
$ivDir = Join-Path $tools.Root 'src\tools\irfanview'
$iv = Join-Path $ivDir 'i_view64.exe'

function Invoke-IrfanViewDownload {
    param([string]$Url, [string]$Destination)
    # The official host shows a click-through interstitial: first request uses
    # the official download page as referer, second uses the same URL and a cookie jar.
    $tmp = "$Destination.part"
    $jar = Join-Path $tools.DownloadsDir 'irfanview.cookies.txt'
    $ua = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/120 Safari/537.36'
    $page = 'https://www.irfanview.net/64bit.htm'
    try {
        New-Item -ItemType Directory -Path (Split-Path $Destination -Parent) -Force | Out-Null
        Write-Log "Downloading IrfanView $ivVersion from $Url"
        curl.exe -fLsS --retry 3 --retry-delay 2 --max-time 300 -c $jar -b $jar -A $ua -e $page -o $tmp $Url
        if ($LASTEXITCODE -ne 0) { throw "curl failed with exit $LASTEXITCODE" }
        curl.exe -fLsS --retry 3 --retry-delay 2 --max-time 300 -c $jar -b $jar -A $ua -e $Url -o $tmp $Url
        if ($LASTEXITCODE -ne 0) { throw "curl failed with exit $LASTEXITCODE" }
        $hash = (Get-FileHash -Path $tmp -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($hash -ne $ivSha256) { throw "IrfanView SHA256 mismatch: got $hash expected $ivSha256" }
        Move-Item $tmp $Destination -Force
        if (Test-Path $jar) { Remove-Item $jar -Force }
    } catch {
        if (Test-Path $tmp) { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
        throw
    }
}

if (-not (Test-Path -LiteralPath $iv)) {
    if (-not (Test-Path -LiteralPath $ivZip)) {
        Invoke-IrfanViewDownload -Url $ivUrl -Destination $ivZip
    } else {
        $hash = (Get-FileHash -Path $ivZip -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($hash -ne $ivSha256) {
            Write-Log 'Cached IrfanView ZIP hash mismatch, re-downloading' 'WARN'
            Remove-Item $ivZip -Force
            Invoke-IrfanViewDownload -Url $ivUrl -Destination $ivZip
        } else {
            Write-Log "Using cached IrfanView ZIP: $ivZip"
        }
    }
    New-Item -ItemType Directory -Path $ivDir -Force | Out-Null
    $oldProgress = $ProgressPreference
    $ProgressPreference = 'SilentlyContinue'  # Expand-Archive progress floods the log
    try {
        Expand-Archive -Path $ivZip -DestinationPath $ivDir -Force
    } finally {
        $ProgressPreference = $oldProgress
    }
    if (-not (Test-Path -LiteralPath $iv)) { throw "IrfanView extraction did not produce $iv" }
    Write-Log "IrfanView $ivVersion ready at $iv" 'OK'
}
$seven = Ensure-SevenZip
if (-not (Test-Path $Exe)) { throw "Source EXE not found: $Exe" }

$appDir = Join-Path $tools.AppsDir $Name
if (-not (Test-Path -LiteralPath (Join-Path $appDir 'config.json'))) { throw "App '$Name' not found: expected apps\$Name\config.json" }
$raw = Join-Path $tools.Root "_scratch\icons\$Name-raw"
$out = Join-Path $appDir 'icons'
New-Item -ItemType Directory -Path $out -Force | Out-Null
# clean raw so stale frames don't leak in from a previous, different EXE
if (Test-Path $raw) { [System.IO.Directory]::Delete($raw, $true) }
New-Item -ItemType Directory -Path $raw -Force | Out-Null

& $seven x -y "-o$raw" $Exe '.rsrc\*' | Out-Null
$extractExit = $LASTEXITCODE
# Do not throw yet: a few old executables contain malformed/unsupported
# resources (AIRPLAY has a bad RCDATA block) that make 7-Zip exit 2 even
# though every usable ICON frame was extracted. Decide after frames are read.

$iconDir = Get-ChildItem -LiteralPath $raw -Recurse -Directory | Where-Object { $_.Name -ieq 'ICON' } | Select-Object -First 1
if (-not $iconDir) { throw "No ICON resource directory found in $Exe" }
$frames = @()
foreach ($f in (Get-ChildItem -LiteralPath $iconDir.FullName -File)) {
    $b = [System.IO.File]::ReadAllBytes($f.FullName)
    if ($b.Length -lt 24) { continue }
    $isPng = ($b[0] -eq 0x89 -and $b[1] -eq 0x50)
    if ($isPng) {
        $w = [int][System.Net.IPAddress]::NetworkToHostOrder([BitConverter]::ToInt32($b, 16))
        $h = [int][System.Net.IPAddress]::NetworkToHostOrder([BitConverter]::ToInt32($b, 20))
        $payload = $b
    } else {
        # ICO with a single image: dims at [6],[7], payload offset [18..21], size [14..17]
        $w = if ($b[6] -eq 0) { 256 } else { [int]$b[6] }
        $h = if ($b[7] -eq 0) { 256 } else { [int]$b[7] }
        $size = [BitConverter]::ToUInt32($b, 14)
        $off = [BitConverter]::ToUInt32($b, 18)
        $payload = New-Object byte[] $size
        [Array]::Copy($b, [int]$off, $payload, 0, [int]$size)
    }
    $frames += [pscustomobject]@{ Path = $f.FullName; Width = $w; Height = $h; Png = $isPng; Payload = $payload }
}
if ($extractExit -gt 1) {
    if ($frames.Count -eq 0) { throw "7-Zip icon extraction failed (exit $extractExit)" }
    Write-Log "[$Name] 7-Zip reported $extractExit resource errors; continuing with $($frames.Count) usable icon frame(s)" 'WARN'
}
Write-Log "[$Name] Found icon frames: $(($frames | ForEach-Object { "$($_.Width)x$($_.Height)" }) -join ', ')"

# Pick the largest square frame as the source for PNG generation
$largest = $frames | Where-Object { $_.Width -eq $_.Height } | Sort-Object Width -Descending | Select-Object -First 1
if (-not $largest) { throw "No usable square icon frame for $Name" }
$src = $largest.Path

# Generate the PNG sizes PortableApps expects
foreach ($sz in @(16, 32, 75, 128)) {
    $dst = Join-Path $out "appicon_$sz.png"
    # Only copy the raw frame byte-for-byte when it is already a real PNG. ICO/DIB
    # frames (.rsrc\ICON\*.ico) are not PNGs even at a matching size; copying one
    # would leave a .png file with an ICO header (seen with Hash 1.04's lone 32x32
    # frame). Always let IrfanView convert non-PNG frames.
    if ($sz -eq $largest.Width -and $largest.Png) {
        Copy-Item $largest.Path $dst -Force
    } else {
        & $iv $src "/resize=($sz,$sz)" "/convert=$dst" /silent | Out-Null
    }
    if (-not (Test-Path $dst)) { throw "Failed to produce $dst" }
}

# Build a multi-size ICO from all distinct frames (skip duplicates by width)
function New-MultiIcon {
    param([object[]]$IconFrames, [string]$OutFile)
    $seen = @{}
    $uniq = @()
    foreach ($fr in ($IconFrames | Sort-Object Width)) {
        if ($seen.ContainsKey($fr.Width)) { continue }
        $seen[$fr.Width] = $true
        $uniq += $fr
    }
    $ms = New-Object System.IO.MemoryStream
    $bw = New-Object System.IO.BinaryWriter($ms)
    $bw.Write([uint16]0); $bw.Write([uint16]1); $bw.Write([uint16]$uniq.Count)
    $offset = 6 + 16 * $uniq.Count
    foreach ($fr in $uniq) {
        $w = if ($fr.Width -ge 256) { 0 } else { [int]$fr.Width }
        $h = if ($fr.Height -ge 256) { 0 } else { [int]$fr.Height }
        $bw.Write([byte]$w); $bw.Write([byte]$h); $bw.Write([byte]0); $bw.Write([byte]0)
        $bw.Write([uint16]1); $bw.Write([uint16]32)
        $bw.Write([uint32]$fr.Payload.Length); $bw.Write([uint32]$offset)
        $offset += $fr.Payload.Length
    }
    foreach ($fr in $uniq) { $bw.Write($fr.Payload) }
    $bw.Flush()
    [System.IO.File]::WriteAllBytes($OutFile, $ms.ToArray())
    $bw.Dispose(); $ms.Dispose()
}
New-MultiIcon -IconFrames $frames -OutFile (Join-Path $out 'appicon.ico')

$ico = [System.IO.File]::ReadAllBytes((Join-Path $out 'appicon.ico'))
$count = [BitConverter]::ToUInt16($ico, 4)
Write-Log "[$Name] Icons imported to $out (appicon.ico with $count sizes)" 'OK'
