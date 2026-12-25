param([hashtable]$Context)

# Merge the three official optional add-on packages into the same App\<AppDir>\
# folder, matching the upstream install instructions (extract to the player
# directory, merge AddIn\ / i18n\ / Skin\):
#   * CodecAddIn-Rebuild-{version}.zip   (18 codec plugins, same release tag)
#   * ExtraAddIn-{version}.zip           (Winamp skins, MAKI, i18n, browser)
#   * extlib.zip = 'TTPlayer外部引用库.zip' (legacy skins/AddIn/mp3PRO.dll, pinned
#     by SHA256 in BundledFiles at a fixed GitHub user-attachments URL)
# The two versioned add-on ZIPs are fetched at the same release tag as the main
# package and verified against that release's official SHA256SUMS.txt, so they
# auto-follow upstream version bumps without a hardcoded per-version hash.
# Their bundled SHA256SUMS.txt / addin-manifest.json metadata is excluded from
# the merge to avoid clobbering each other.

$version = $Context.Version
$appDir  = Join-Path $Context.PafDir "App\$($Context.Config.AppDirName)"
$stage   = $Context.StageRoot
$seven   = $Context.Tools.SevenZip
$tag     = Get-Date -Format 'HHmmss'
$work    = Join-Path $stage "_ttp_addons_$tag"
New-Item -ItemType Directory -Path $work -Force | Out-Null

$releaseBase = "https://github.com/Sonic853/TTPlayer/releases/download/$version"
$sumsFile = Join-Path $work 'SHA256SUMS.txt'
Invoke-Download -Url "$releaseBase/SHA256SUMS.txt" -Destination $sumsFile | Out-Null

# Parse "<sha256>  <filename>" lines into a lookup table.
$sums = @{}
foreach ($line in (Get-Content -LiteralPath $sumsFile)) {
    if ($line -match '^\s*([0-9a-fA-F]{64})\s+(\S+)\s*$') {
        $sums[$Matches[2]] = $Matches[1].ToLowerInvariant()
    }
}

$versionedNames = @(
    "CodecAddIn-Rebuild-$version.zip",
    "ExtraAddIn-$version.zip"
)
$archives = @()
foreach ($name in $versionedNames) {
    if (-not $sums.ContainsKey($name)) {
        throw "SHA256SUMS.txt for release $version does not list $name"
    }
    $dst = Join-Path $work $name
    Invoke-Download -Url "$releaseBase/$name" -Destination $dst -Sha256 $sums[$name] -ShaSource 'bundled-pin' | Out-Null
    $archives += $dst
}

# Fixed external reference library fetched by BundledFiles into App\<AppDir>\extlib.zip.
# Move it out of App\ into the scratch staging area (S: mapped drive: avoid Remove-Item,
# and never leave the zip to be packed into the PAF).
$extlib = Join-Path $appDir 'extlib.zip'
if (-not (Test-Path -LiteralPath $extlib -PathType Leaf)) {
    throw "Bundled external reference library not found at $extlib"
}
$extlibWork = Join-Path $work 'extlib.zip'
Move-Item -LiteralPath $extlib -Destination $extlibWork -Force
$archives += $extlibWork

# Metadata files that repeat across add-on bundles; exclude them from the merge.
$excludeNames = @('SHA256SUMS.txt', 'addin-manifest.json', 'FAQ.txt')
$copied = 0
foreach ($arc in $archives) {
    $out = Join-Path $work ("x_" + [IO.Path]::GetFileNameWithoutExtension($arc))
    New-Item -ItemType Directory -Path $out -Force | Out-Null
    & $seven x $arc "-o$out" -y | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "7-Zip failed to extract $arc (exit $LASTEXITCODE)" }
    Get-ChildItem -LiteralPath $out -Recurse -File | Where-Object { $_.Name -notin $excludeNames } | ForEach-Object {
        $rel = $_.FullName.Substring($out.Length).TrimStart('\', '/')
        $dst = Join-Path $appDir $rel
        $parent = Split-Path $dst -Parent
        if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
        Copy-Item -LiteralPath $_.FullName -Destination $dst -Force
        $copied++
    }
}
Write-Log "Merged $copied add-on files (CodecAddIn, ExtraAddIn, external reference library) into App\$($Context.Config.AppDirName)"
