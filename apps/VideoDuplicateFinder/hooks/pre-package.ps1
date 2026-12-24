param([hashtable]$Context)

# Video Duplicate Finder's native FFmpeg binding (FFmpeg.AutoGen) requires
# FFmpeg 9.x SHARED libraries plus ffmpeg.exe / ffprobe.exe. The official
# FfmpegDownloader places them in <app>\bin (CoreUtils.CurrentFolder\bin),
# and FFmpegHelper.FindFFmpegLibraryFiles sets ffmpeg.RootPath to the folder
# containing ffmpeg.exe. BundledFiles fetched the pinned FFmpeg 9.1 GPL shared
# zip into App\<AppDir>\ffmpeg-bin.zip; unpack it into the same bin\ layout so
# VDF never needs to auto-download anything at runtime (offline portable).

$appDir = Join-Path $Context.PafDir "App\$($Context.Config.AppDirName)"
$zip = Join-Path $appDir 'ffmpeg-bin.zip'
if (-not (Test-Path -LiteralPath $zip -PathType Leaf)) {
    throw "Bundled FFmpeg archive not found at $zip"
}

# Work inside StageRoot (outside PafDir) so nothing extra is packed into the PAF.
# Use unique names and Move-Item instead of Remove-Item: S: is a mapped drive
# whose Recycle Bin is unavailable, so deleting files there can fail closed.
$tag = Get-Date -Format 'HHmmss'
$extract = Join-Path $Context.StageRoot "_ffmpeg_bundle_$tag"
New-Item -ItemType Directory -Path $extract -Force | Out-Null

$seven = $Context.Tools.SevenZip
& $seven x $zip "-o$extract" -y | Out-Null
if ($LASTEXITCODE -ne 0) { throw "7-Zip failed to extract FFmpeg bundle (exit $LASTEXITCODE)" }

# Locate the extracted bin\ directory that holds ffmpeg.exe.
$ffmpegExe = Get-ChildItem -LiteralPath $extract -Recurse -File -Filter 'ffmpeg.exe' | Select-Object -First 1
if (-not $ffmpegExe) { throw "ffmpeg.exe not found inside $zip" }
$srcBin = $ffmpegExe.DirectoryName
$srcRoot = Split-Path $srcBin -Parent

$dstBin = Join-Path $appDir 'bin'
New-Item -ItemType Directory -Path $dstBin -Force | Out-Null

# Copy ffmpeg.exe, ffprobe.exe and all shared DLLs; skip ffplay.exe (unused by VDF).
$copied = 0
Get-ChildItem -LiteralPath $srcBin -File | Where-Object {
    $_.Name -in @('ffmpeg.exe', 'ffprobe.exe') -or $_.Extension -ieq '.dll'
} | ForEach-Object {
    Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $dstBin $_.Name) -Force
    $copied++
}

# Ship the FFmpeg GPL license alongside the binaries for compliance.
$lic = Get-ChildItem -LiteralPath $srcRoot -File -Filter 'LICENSE*.txt' | Select-Object -First 1
if ($lic) {
    Copy-Item -LiteralPath $lic.FullName -Destination (Join-Path $appDir 'ffmpeg-LICENSE.txt') -Force
}

# Move the fetched zip out of App\ into the scratch staging area (never packed).
Move-Item -LiteralPath $zip -Destination (Join-Path $Context.StageRoot "ffmpeg-bin-$tag.zip") -Force
Write-Log "Bundled $copied FFmpeg 9.1 shared files into App\$($Context.Config.AppDirName)\bin (official layout)"
