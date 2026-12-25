param([hashtable]$Context)

# Krokiet invokes ffmpeg.exe / ffprobe.exe via Command::new("ffmpeg") from PATH
# (czkawka_core/src/common/ffmpeg_utils.rs). On Windows, CreateProcess searches
# the executable's own directory first, so placing a pinned FFmpeg 9.1 GPL shared
# build right next to krokiet.exe makes all video/audio tools work offline without
# modifying PATH or the shared launcher script. BundledFiles fetched the zip into
# App\<AppDir>\ffmpeg-bin.zip; unpack it and copy the binaries beside krokiet.exe.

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

$ffmpegExe = Get-ChildItem -LiteralPath $extract -Recurse -File -Filter 'ffmpeg.exe' | Select-Object -First 1
if (-not $ffmpegExe) { throw "ffmpeg.exe not found inside $zip" }
$srcBin = $ffmpegExe.DirectoryName
$srcRoot = Split-Path $srcBin -Parent

# Copy ffmpeg.exe, ffprobe.exe and all shared DLLs next to krokiet.exe.
$copied = 0
Get-ChildItem -LiteralPath $srcBin -File | Where-Object {
    $_.Name -in @('ffmpeg.exe', 'ffprobe.exe') -or $_.Extension -ieq '.dll'
} | ForEach-Object {
    Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $appDir $_.Name) -Force
    $copied++
}

# Ship the FFmpeg GPL license alongside the binaries for compliance.
$lic = Get-ChildItem -LiteralPath $srcRoot -File -Filter 'LICENSE*.txt' | Select-Object -First 1
if ($lic) {
    Copy-Item -LiteralPath $lic.FullName -Destination (Join-Path $appDir 'ffmpeg-LICENSE.txt') -Force
}

# Move the fetched zip out of App\ into the scratch staging area (never packed).
Move-Item -LiteralPath $zip -Destination (Join-Path $Context.StageRoot "ffmpeg-bin-$tag.zip") -Force
Write-Log "Bundled $copied FFmpeg 9.1 shared files into App\$($Context.Config.AppDirName) (beside krokiet.exe)"
