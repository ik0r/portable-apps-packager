<#
.SYNOPSIS
  Decide WHICH apps need a rebuild, one app at a time, and which ones only
  need a state sync (Release exists but the repo did not catch up).

.DESCRIPTION
  For each selected app this script:

    1. Resolves the upstream version (network probe, no bytes downloaded).
    2. Computes a stable build fingerprint via Get-AppInputHashes in common.ps1
       (config.json with installed normalized away, resources\, icons\, hooks\,
       files\, shared scripts and toolchain pins).
    3. Builds a per-app Release tag:  <AppId>-<Version>-<12-hex fingerprint>.
    4. Checks whether that Release already exists via `gh release view`.
       - No Release  -> BUILD (added to the build matrix).
       - Release exists but repo state is stale (version not written back,
         manifest missing, or input hashes differ) -> SYNC-ONLY. This is the
         self-heal path after a partial build or a failed commit/push.
       - Release exists and repo is current -> SKIP.

  Outputs to $env:GITHUB_OUTPUT (BOM-less UTF-8):
    apps=<JSON array of {app,id,version,tag}>   # build matrix.include
    appids=<comma-separated built ids>
    count=<number of apps to build>
    syncapps=<JSON array of {id,version,tag}>   # sync-only download list
    syncids=<comma-separated sync-only ids>
    allids=<built + sync-only ids>              # -Apps for sync-and-commit.ps1
    synccount=<number of sync-only apps>

  Also writes logs\check-latest.json (merged version report) and
  logs\build-plan.json (full audit trail) without touching the repo state.

.PARAMETER Apps
  'all' (default), or a comma-separated subset. Accepts both the app directory
  name (e.g. pixpin) and the config Id (e.g. PixPinPortable), case-insensitive.

.PARAMETER Force
  Rebuild and republish even if the Release tag already exists. The old Release
  is NOT deleted here: the publish step replaces it only after the new package
  has built and verified.

.NOTES
  Every probe and config read is isolated: one broken app is logged and skipped
  instead of aborting the whole run.

  `gh` leaves a non-zero $LASTEXITCODE behind for "release not found", so the
  script ends with an explicit exit 0/1.

  Run locally WITHOUT GITHUB_OUTPUT to print the decisions to stdout:
    .\scripts\detect.ps1
    .\scripts\detect.ps1 -Apps pixpin,snipaste

  Dot-source with $script:SkipMain = $true to use the helpers in tests.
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

function Invoke-DetectMain {
    $tools = Get-ToolPaths
    New-Item -ItemType Directory -Path $tools.LogsDir -Force | Out-Null

    # -------------------------------------------------------- select apps ---
    $appDirs = @(Get-AppDirs)
    $byKey = @{}
    foreach ($d in $appDirs) {
        try {
            $cfg = Read-AppConfig -AppDir $d.FullName
            $byKey[$d.Name.ToLowerInvariant()] = $d
            $byKey[[string]$cfg.Id.ToLowerInvariant()] = $d
        } catch {
            Write-Log "$($d.Name): invalid config, skipping - $_" 'WARN'
        }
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

    # -------------------------------------------------------- decide per app ---
    $rows = @()      # logs\check-latest.json (same shape as check.ps1)
    $plan = @()      # logs\build-plan.json (build matrix, with fingerprint)
    $syncPlan = @()  # Release exists, but repo state needs a sync-only pass

    foreach ($d in $requested) {
        try {
            $cfg = Read-AppConfig -AppDir $d.FullName
        } catch {
            Write-Log "$($d.Name): invalid config, skipping - $_" 'WARN'
            continue
        }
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

            $inputs = Get-AppInputHashes -AppDir $d.FullName
            $fp = Get-InputHashFingerprint -InputHashes $inputs
        } catch {
            Write-Log "$id`: version probe / fingerprint failed, skipping - $_" 'WARN'
            continue
        }

        $tag = '{0}-{1}-{2}' -f (ConvertTo-TagToken $id), (ConvertTo-TagToken $version), $fp.Substring(0, 12)

        $exists = ((Invoke-GhNative -Arguments @('release', 'view', $tag)) -eq 0)
        $stale = $false
        $legacyManifest = $false
        if ($exists -and -not $Force) {
            $legacyManifest = -not (Test-AppManifestHasFingerprint -Config $cfg -Version $version -OutputDir $tools.OutputDir)
            $stale = Test-AppNeedsSync -Config $cfg -Version $version -InputHashes $inputs -OutputDir $tools.OutputDir
        }
        # A legacy manifest can never be repaired by syncing the same legacy
        # Release again: rebuild once so the published manifest gains the field.
        $decision = Get-AppDecision -ReleaseExists $exists -NeedsSync $stale -Force:$Force
        if ($legacyManifest -and $decision -eq 'sync') { $decision = 'build' }

        if ($decision -eq 'skip') {
            Write-Log "SKIP $id $version`: release $tag already exists and repo is current"
            continue
        }
        if ($decision -eq 'sync') {
            Write-Log "SYNC-ONLY $id $version`: release $tag exists, repo state is stale" 'WARN'
            $syncPlan += [ordered]@{ id = $id; version = $version; tag = $tag; fingerprint = $fp }
            continue
        }
        if ($exists -and $Force) {
            Write-Log "FORCE $id $version`: republishing existing release $tag after build" 'WARN'
        } else {
            Write-Log "BUILD $id $version -> $tag" 'OK'
        }
        $plan += [ordered]@{
            app = $d.Name; id = $id; version = $version; tag = $tag; fingerprint = $fp
        }
    }

    # -------------------------------------------------------------- outputs ---
    Write-Utf8NoBom (Join-Path $tools.LogsDir 'check-latest.json') ((ConvertTo-Json -InputObject $rows -Depth 6) + "`n")
    $audit = @($plan) + @($syncPlan | ForEach-Object { [ordered]@{
        app = $_.id; id = $_.id; version = $_.version; tag = $_.tag; syncOnly = $true
    } })
    Write-Utf8NoBom (Join-Path $tools.LogsDir 'build-plan.json') ((ConvertTo-Json -InputObject $audit -Depth 6) + "`n")

    $matrix = @($plan | ForEach-Object {
        [ordered]@{ app = $_.app; id = $_.id; version = $_.version; tag = $_.tag }
    })
    $syncMatrix = @($syncPlan | ForEach-Object {
        [ordered]@{ id = $_.id; version = $_.version; tag = $_.tag }
    })
    $allIds = @()
    foreach ($p in @($plan) + @($syncPlan)) { if ($allIds -notcontains $p.id) { $allIds += $p.id } }

    $summary = "apps=$(ConvertTo-Json -InputObject $matrix -Compress -Depth 6)`n" +
               "appids=$(@($plan | ForEach-Object { $_.id }) -join ',')`n" +
               "count=$($plan.Count)`n" +
               "syncapps=$(ConvertTo-Json -InputObject $syncMatrix -Compress -Depth 6)`n" +
               "syncids=$(@($syncPlan | ForEach-Object { $_.id }) -join ',')`n" +
               "allids=$($allIds -join ',')`n" +
               "synccount=$($syncPlan.Count)`n"

    if ($env:GITHUB_OUTPUT) {
        [System.IO.File]::AppendAllText($env:GITHUB_OUTPUT, $summary, (New-Object System.Text.UTF8Encoding($false)))
        Write-Host $summary
    } else {
        Write-Host "--- local decision (no GITHUB_OUTPUT) ---"
        Write-Host $summary
    }

    Write-Log "Decision: $($plan.Count) build(s), $($syncPlan.Count) sync-only of $($requested.Count) app(s)."
    exit 0
}

if ($MyInvocation.InvocationName -ne '.' -and -not $script:SkipMain) { Invoke-DetectMain }
