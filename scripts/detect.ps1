<#
.SYNOPSIS
  Decide WHICH apps need a rebuild, one app at a time.

.DESCRIPTION
  Replaces the old "one global tag for all apps" detector. For each selected app
  this script:

    1. Resolves the upstream version (network probe, no bytes downloaded).
    2. Computes a stable build fingerprint from everything that can change the
       produced .paf.exe: config.json (with the CI-synced installed version
       normalized away), resources\, icons\, hooks\, and the shared build
       engine (scripts + toolchain pins).
    3. Builds a per-app Release tag:  <AppId>-<Version>-<12-hex fingerprint>.
       The tag is searchable by app name in the Release list, and the matching
       Release contains ONLY that app's .paf.exe + manifest.
    4. Checks whether that Release already exists via `gh release view`. An
       unchanged app is skipped; a changed app is added to the build plan.
       With -Force an existing Release is slated for replacement; the publish
       step deletes it only after the new package has built and verified.

  Outputs to $env:GITHUB_OUTPUT (BOM-less UTF-8):
    apps=<JSON array of {app,id,version,tag}>   # matrix.include in build.yml
    appids=<comma-separated config Ids>         # -Apps for sync-and-commit.ps1
    count=<number of apps to build>

  Also writes logs\check-latest.json (merged version report for the sync job)
  and logs\build-plan.json (full plan, including fingerprints) for local audits.

.PARAMETER Apps
  'all' (default), or a comma-separated subset. Accepts both the app directory
  name (e.g. pixpin) and the config Id (e.g. PixPinPortable), case-insensitive.

.PARAMETER Force
  Delete an existing Release for the resolved tag before rebuilding it. Use
  this only when you intentionally want to republish identical inputs.

.NOTES
  Every probe is isolated: one broken app config or dead version URL is logged
  and skipped instead of aborting the whole run.

  `gh` leaves a non-zero $LASTEXITCODE behind for "release not found", so the
  script ends with an explicit exit 0/1 (the Actions powershell wrapper would
  otherwise fail the step).

  Run locally WITHOUT GITHUB_OUTPUT to print the decisions to stdout:
    .\scripts\detect.ps1
    .\scripts\detect.ps1 -Apps pixpin,snipaste
#>
param(
    [string]$Apps = 'all',
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Set-Location $root
. (Join-Path $PSScriptRoot 'common.ps1')
. (Join-Path $PSScriptRoot 'gh-helpers.ps1')

$tools = Get-ToolPaths
New-Item -ItemType Directory -Path $tools.LogsDir -Force | Out-Null

# ---------------------------------------------------------------- helpers ---
function ConvertTo-TagToken {
    param([string]$Value)
    $t = $Value -replace '[^A-Za-z0-9._-]', '-'
    $t = $t -replace '-{2,}', '-'
    $t = $t.Trim('-', '.')
    if (-not $t) { $t = 'x' }
    return $t
}

# A stable fingerprint of every repo-side input that can change the bytes of
# this app's .paf.exe. Deliberately EXCLUDES:
#   - version.installed (written back by CI after each build -> otherwise every
#     successful build would invalidate its own tag and rebuild forever)
#   - README.md / output\*.manifest.json (build results, not build inputs)
#   - logs\ / downloads\ / staging\ (gitignored caches and scratch space)
function Get-AppBuildFingerprint {
    param([string]$AppDir)

    $cfgPath = Join-Path $AppDir 'config.json'
    $text = [System.IO.File]::ReadAllText($cfgPath, (New-Object System.Text.UTF8Encoding($false)))
    $normalized = [regex]::Replace($text, '("installed"\s*:\s*")[^"]*(")', '$1$2')

    $parts = [ordered]@{}
    $parts['config'] = Get-TextSha256 -Text $normalized
    foreach ($sub in @('resources', 'icons', 'hooks')) {
        $parts[$sub] = Get-DirectoryTreeSha256 -Path (Join-Path $AppDir $sub)
    }

    # Shared build engine. A change here can change every package, so it is
    # part of every app's fingerprint (the reference repo rebuilds all images
    # when its shared agent changes; this is the same cascade, expressed as a
    # per-app hash instead of a paths-filter rule).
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
    # bootstrap.ps1 pins are also in common.ps1, but list them explicitly so a
    # toolchain bump is visible even if the surrounding source is reformatted.
    foreach ($spec in (Get-BootstrapToolSpecs)) {
        [void]$sb.AppendLine("tool:$($spec.Name)`t$($spec.Sha)`t$($spec.File)")
    }
    $parts['engine'] = Get-TextSha256 -Text $sb.ToString()

    $canonical = (@($parts.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join "`n")
    return Get-TextSha256 -Text $canonical
}

# ------------------------------------------------------------ select apps ---
$appDirs = @(Get-AppDirs)
$byKey = @{}
foreach ($d in $appDirs) {
    $cfg = Read-AppConfig -AppDir $d.FullName
    $byKey[$d.Name.ToLowerInvariant()] = $d
    $byKey[[string]$cfg.Id.ToLowerInvariant()] = $d
}

$requested = @()
if (-not $Apps -or $Apps -eq 'all') {
    $requested = $appDirs
} else {
    foreach ($token in ($Apps -split ',')) {
        $key = $token.Trim().ToLowerInvariant()
        if (-not $key) { continue }
        if (-not $byKey.ContainsKey($key)) {
            $valid = @($byKey.Keys | Sort-Object) -join ', '
            throw "Unknown app '$token'. Valid values: $valid (or 'all')"
        }
        $requested += $byKey[$key]
    }
}
# A user may mix a directory name and its Id (e.g. "pixpin,PixPinPortable").
$seen = @{}
$requested = @($requested | Where-Object {
    if ($seen.ContainsKey($_.FullName)) { return $false }
    $seen[$_.FullName] = $true; return $true
})

Write-Log "Incremental build: $($requested.Count) app(s) selected; Force=$Force"

# -------------------------------------------------------- decide per app ----
$rows = @()      # logs\check-latest.json (same shape as check.ps1)
$plan = @()      # logs\build-plan.json (full, with fingerprint)

foreach ($d in $requested) {
    $cfg = Read-AppConfig -AppDir $d.FullName
    $id = [string]$cfg.Id
    try {
        $info = Resolve-VersionSource -Config $cfg -VersionOnly
        $version = [string]$info.Version
        if (-not $version) { throw 'empty version from probe' }
        $rows += [pscustomobject]@{
            App = $id
            Installed = [string]$cfg.InstalledVersion
            Latest = $version
            Update = if (Compare-Version $version $cfg.InstalledVersion) { 'YES' } else { 'no' }
            Released = $info.ReleaseDate
        }
        Write-Log "$id`: installed=$($cfg.InstalledVersion) latest=$version update=$($rows[-1].Update)"
    } catch {
        # One bad probe must not block the other apps.
        Write-Log "$id`: version probe failed, skipping - $_" 'WARN'
        continue
    }

    $fp = Get-AppBuildFingerprint -AppDir $d.FullName
    $tag = '{0}-{1}-{2}' -f (ConvertTo-TagToken $id), (ConvertTo-TagToken $version), $fp.Substring(0, 12)

    $exists = ((Invoke-GhNative -Arguments @('release', 'view', $tag)) -eq 0)
    if ($exists) {
        if (-not $Force) {
            Write-Log "SKIP $id $version`: release $tag already exists"
            continue
        }
        # Do NOT delete here: a failed build must not destroy the last good
        # Release. The publish step replaces it only after the new package is
        # built and verified.
        Write-Log "Force requested: will republish release $tag after build" 'WARN'
    }

    Write-Log "BUILD $id $version -> $tag" 'OK'
    $plan += [ordered]@{
        app = $d.Name; id = $id; version = $version; tag = $tag; fingerprint = $fp
    }
}

# -------------------------------------------------------------- outputs -----
Write-Utf8NoBom (Join-Path $tools.LogsDir 'check-latest.json') ((ConvertTo-Json -InputObject $rows -Depth 6) + "`n")
Write-Utf8NoBom (Join-Path $tools.LogsDir 'build-plan.json') ((ConvertTo-Json -InputObject $plan -Depth 6) + "`n")

$matrix = @($plan | ForEach-Object {
    [ordered]@{ app = $_.app; id = $_.id; version = $_.version; tag = $_.tag }
})
$matrixJson = ConvertTo-Json -InputObject $matrix -Compress -Depth 6
$appIds = @($plan | ForEach-Object { $_.id }) -join ','
$summary = "apps=$matrixJson`nappids=$appIds`ncount=$($plan.Count)`n"

if ($env:GITHUB_OUTPUT) {
    [System.IO.File]::AppendAllText($env:GITHUB_OUTPUT, $summary, (New-Object System.Text.UTF8Encoding($false)))
    Write-Host $summary
} else {
    Write-Host "--- local decision (no GITHUB_OUTPUT) ---"
    Write-Host $summary
}

Write-Log "Decision: $($plan.Count) of $($requested.Count) app(s) need a build."
exit 0
