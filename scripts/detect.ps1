<#
.SYNOPSIS
  Decide WHICH apps this CI run should build and publish.

.DESCRIPTION
  There is no fingerprint and no repo-state reconciliation. The Release tag is
  simply <AppId>-<Version>, so "already published" is one `gh release view`:

    * push                 - paths-filter names the apps whose own directory
                             changed; a shared-script/workflow change selects
                             every app. Selected apps are always rebuilt.
    * schedule             - probe every app; build only when its version's
                             Release tag is missing (i.e. a new version).
    * workflow_dispatch    - build the requested subset (or all).

  A manual run or a directory change republishes the same tag when the version
  did not change; the publish step deletes that Release only after the new
  package has built and verified.

  Outputs to $env:GITHUB_OUTPUT (BOM-less UTF-8):
    apps=<JSON array of plan entries>   # one per app to build
    ids=<comma-separated app directory names>
    count=<number of apps to build>

  Each plan entry carries the fully resolved build inputs so no downstream job
  probes again: app,id,version,tag,url,fallback,sha256,shaSource.

  Also writes logs\check-latest.json (version report) and
  logs\build-plan.json (this run's plan) for audit.

.PARAMETER Apps
  'all' (default), or a comma-separated subset. Both app directory names and
  config Ids are accepted, case-insensitive.

.PARAMETER Changed
  JSON array of paths-filter names that matched on a push event.

.PARAMETER Event
  push | schedule | workflow_dispatch. Defaults to schedule.

.NOTES
  Run locally WITHOUT GITHUB_OUTPUT to print the decisions to stdout:
    .\scripts\detect.ps1
    .\scripts\detect.ps1 -Event push -Changed '["pixpin"]'
    .\scripts\detect.ps1 -Event workflow_dispatch -Apps pixpin,snipaste
#>
param(
    [string]$Apps = 'all',
    [string]$Changed = '[]',
    [string]$Event = 'schedule'
)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Set-Location $root
. (Join-Path $PSScriptRoot 'common.ps1')
. (Join-Path $PSScriptRoot 'gh-helpers.ps1')

function Invoke-DetectMain {
    $tools = Get-ToolPaths
    New-Item -ItemType Directory -Path $tools.LogsDir -Force | Out-Null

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

    # Paths-filter emits app directory names. Map them to the same objects the
    # manual selection uses, then let the pure helper apply the event rules.
    $changedNames = @()
    foreach ($c in (ConvertFrom-JsonArray -Json $Changed)) {
        $key = ([string]$c).Trim().ToLowerInvariant()
        if ($key) { $changedNames += $key }
    }
    $manual = $Apps
    if ($Event -eq 'workflow_dispatch' -and $Apps -and $Apps -ne 'all') {
        # Accept both directory names and config Ids; normalize to directory
        # names before the pure helper validates them.
        $tokens = @()
        foreach ($token in ($Apps -split ',')) {
            $k = $token.Trim().ToLowerInvariant()
            if (-not $k) { continue }
            if (-not $byKey.ContainsKey($k)) {
                $valid = @($byKey.Keys | Sort-Object) -join ', '
                Write-Log "Unknown app '$token'. Valid values: $valid (or 'all')" 'ERROR'
                exit 1
            }
            $tokens += $byKey[$k].Name
        }
        $manual = $tokens -join ','
    }
    try {
        $candidates = @(Get-DetectCandidates -Event $Event -Apps $manual `
            -Changed $changedNames -All @($appDirs | ForEach-Object { $_.Name }))
    } catch {
        Write-Log "Invalid selection: $_" 'ERROR'
        exit 1
    }

    Write-Log "Build decision: event=$Event candidates=$($candidates.Count)"

    $rows = @()
    $plan = @()
    $skipped = @()

    foreach ($name in $candidates) {
        if (-not $byKey.ContainsKey($name.ToLowerInvariant())) {
            Write-Log "Unknown app directory '$name', skipping" 'WARN'
            continue
        }
        $d = $byKey[$name.ToLowerInvariant()]
        try {
            $cfg = Read-AppConfig -AppDir $d.FullName
        } catch {
            Write-Log "$name`: invalid config, skipping - $_" 'WARN'
            continue
        }
        $id = [string]$cfg.Id
        try {
            # Full resolve (not -VersionOnly): the plan carries the resolved
            # URL/SHA so build.ps1 never probes again. This keeps detect the
            # single source of truth and makes the tag deterministic across
            # the matrix leg and finalize. It reads web/API text only — no ZIP.
            $info = Resolve-VersionSource -Config $cfg
            $version = [string]$info.Version
            if (-not $version) { throw 'empty version from probe' }
            if ($version -eq 'ERR' -or $version -eq '?') { throw "unresolved version '$version'" }
            $rows += [pscustomobject]@{
                App = $id
                Installed = [string]$cfg.InstalledVersion
                Latest = $version
                Update = if (Compare-Version $version $cfg.InstalledVersion) { 'YES' } else { 'no' }
                Released = $info.ReleaseDate
            }
        } catch {
            Write-Log "$id`: version probe failed, skipping - $_" 'WARN'
            continue
        }

        # Same pin precedence as build.ps1: an explicit config pin wins over
        # the probe's digest (GitHub digest / sidecar).
        $planSha = if ($cfg.ExpectedSha256) { [string]$cfg.ExpectedSha256 } else { [string]$info.ExpectedSha256 }
        $planShaSource = if ($cfg.ExpectedSha256) { 'config' } else { [string]$info.ExpectedShaSource }

        $tag = '{0}-{1}' -f (ConvertTo-TagToken $id), (ConvertTo-TagToken $version)
        $exists = ((Invoke-GhNative -Arguments @('release', 'view', $tag)) -eq 0)

        # On a schedule the only trigger is a new upstream version: skip when
        # that version is already published. Push and manual runs are explicit
        # requests, so they republish regardless of tag existence.
        if ($Event -eq 'schedule' -and $exists) {
            Write-Log "SKIP $id $version`: Release $tag already exists"
            $skipped += $id
            continue
        }

        if ($exists) {
            Write-Log "REBUILD $id $version`: republishing $tag after build/verify"
        } else {
            Write-Log "BUILD $id $version -> $tag" 'OK'
        }
        $plan += [ordered]@{
            app       = $d.Name
            id        = $id
            version   = $version
            tag       = $tag
            url       = [string]$info.Url
            fallback  = [string]$info.Fallback
            sha256    = $planSha
            shaSource = $planShaSource
        }
    }

    Write-Utf8NoBom (Join-Path $tools.LogsDir 'check-latest.json') ((ConvertTo-Json -InputObject $rows -Depth 6) + "`n")
    Write-Utf8NoBom (Join-Path $tools.LogsDir 'build-plan.json') ((ConvertTo-Json -InputObject $plan -Depth 6) + "`n")

    $matrix = @($plan | ForEach-Object {
        [ordered]@{
            app = $_.app; id = $_.id; version = $_.version; tag = $_.tag
            url = $_.url; fallback = $_.fallback; sha256 = $_.sha256; shaSource = $_.shaSource
        }
    })
    $appsJson = ConvertTo-Json -InputObject $matrix -Compress -Depth 6
    if (-not $appsJson -or $appsJson -eq '{}') { $appsJson = '[]' }
    $ids = @($plan | ForEach-Object { $_.app }) -join ','
    $summary = "apps=$appsJson`nids=$ids`ncount=$($plan.Count)`n"

    if ($env:GITHUB_OUTPUT) {
        [System.IO.File]::AppendAllText($env:GITHUB_OUTPUT, $summary, (New-Object System.Text.UTF8Encoding($false)))
    } else {
        Write-Host "--- local decision (no GITHUB_OUTPUT) ---"
    }
    Write-Host $summary
    Write-Log "Decision: $($plan.Count) build(s), $($skipped.Count) skipped of $($candidates.Count) candidate(s)."
    exit 0
}

if ($MyInvocation.InvocationName -ne '.' -and -not $script:SkipMain) { Invoke-DetectMain }
