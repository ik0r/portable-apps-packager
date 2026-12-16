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
.PARAMETER IrfanViewPath
  Optional path to i_view64.exe (or its directory). Auto-detected when omitted:
  $env:IRFANVIEW_PATH, PATH, <repo>\tools\irfanview\, the PortableApps folder
  next to the repo, and the default Program Files locations.
#>
param(
    [Parameter(Mandatory = $true)][string]$Name,
    [Parameter(Mandatory = $true)][string]$Exe,
    [string]$IrfanViewPath
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')
$tools = Get-ToolPaths

function Resolve-IrfanView {
    param([string]$Explicit)

    $candidates = @()
    if ($Explicit) {
        if (Test-Path -LiteralPath $Explicit -PathType Container) {
            $Explicit = Join-Path $Explicit 'i_view64.exe'
        }
        if (-not (Test-Path -LiteralPath $Explicit -PathType Leaf)) {
            throw "IrfanViewPath not found: $Explicit"
        }
        return (Resolve-Path -LiteralPath $Explicit).Path
    }
    if ($env:IRFANVIEW_PATH) { $candidates += $env:IRFANVIEW_PATH }
    foreach ($cmdName in @('i_view64.exe', 'i_view.exe')) {
        $cmd = Get-Command $cmdName -ErrorAction SilentlyContinue
        if ($cmd) { $candidates += $cmd.Source }
    }

    $repoParent = Split-Path -Parent $tools.Root
    $pf86 = ${env:ProgramFiles(x86)}
    $candidates += @(
        (Join-Path $tools.Root 'tools\irfanview\i_view64.exe'),
        (Join-Path $tools.Root 'tools\irfanview\i_view.exe'),
        (Join-Path $repoParent 'PortableApps\IrfanViewPortable\App\IrfanView64\i_view64.exe'),
        (Join-Path $repoParent 'PortableApps\IrfanViewPortable\App\IrfanView\i_view.exe'),
        (Join-Path $env:ProgramFiles 'IrfanView\i_view64.exe')
    )
    if ($pf86) { $candidates += (Join-Path $pf86 'IrfanView\i_view.exe') }

    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) {
            return (Resolve-Path -LiteralPath $c).Path
        }
    }
    throw "IrfanView not found. Pass -IrfanViewPath <path>, set IRFANVIEW_PATH, put i_view64.exe in <repo>\tools\irfanview\, or install IrfanView. Tried: $($candidates -join '; ')"
}

$iv = Resolve-IrfanView -Explicit $IrfanViewPath
if (-not (Test-Path $tools.SevenZip)) { throw "7-Zip not found at $($tools.SevenZip)" }
if (-not (Test-Path $Exe)) { throw "Source EXE not found: $Exe" }

$appDir = Join-Path $tools.AppsDir $Name
if (-not (Test-Path -LiteralPath (Join-Path $appDir 'config.json'))) { throw "App '$Name' not found: expected apps\$Name\config.json" }
$raw = Join-Path $tools.Root "_scratch\icons\$Name-raw"
$out = Join-Path $appDir 'icons'
New-Item -ItemType Directory -Path $out -Force | Out-Null
# clean raw so stale frames don't leak in from a previous, different EXE
if (Test-Path $raw) { [System.IO.Directory]::Delete($raw, $true) }
New-Item -ItemType Directory -Path $raw -Force | Out-Null

& $tools.SevenZip x -y "-o$raw" $Exe '.rsrc\*' | Out-Null
if ($LASTEXITCODE -gt 1) { throw "7-Zip icon extraction failed (exit $LASTEXITCODE)" }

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
Write-Log "[$Name] Found icon frames: $(($frames | ForEach-Object { "$($_.Width)x$($_.Height)" }) -join ', ')"

# Pick the largest square frame as the source for PNG generation
$largest = $frames | Where-Object { $_.Width -eq $_.Height } | Sort-Object Width -Descending | Select-Object -First 1
if (-not $largest) { throw "No usable square icon frame for $Name" }
$src = $largest.Path

# Generate the PNG sizes PortableApps expects
foreach ($sz in @(16, 32, 75, 128)) {
    $dst = Join-Path $out "appicon_$sz.png"
    if ($sz -eq $largest.Width) {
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
