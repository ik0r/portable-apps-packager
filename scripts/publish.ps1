<#
.SYNOPSIS
  Build ONE app and publish its per-app Release. One matrix leg calls this.

.DESCRIPTION
  A matrix leg owns exactly one app: build, verify, then publish <AppId>-<Version>
  with the .paf.exe and its manifest as assets. It does NOT write any git state
  (no config.json, no output manifests, no commit) — that is finalize.ps1's single job,
  so 17 parallel legs never race on main.

  The version comes from detect.ps1's plan (the only version probe this run),
  so the tag here always matches the tag detect decided on.

.PARAMETER PlanEntry
  JSON object for ONE app from detect.ps1's plan: app,id,version,tag,url,
  fallback,sha256,shaSource. The resolved fields are passed straight to
  build.ps1 so this leg never probes upstream again.

.PARAMETER DryRun
  Report the action without building or publishing.
#>
param(
    [Parameter(Mandatory = $true)][string]$PlanEntry,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Set-Location $root
. (Join-Path $PSScriptRoot 'common.ps1')
. (Join-Path $PSScriptRoot 'gh-helpers.ps1')

try { $entry = $PlanEntry | ConvertFrom-Json }
catch { throw "Invalid -PlanEntry JSON: $_" }
$App = [string]$entry.app
$Id = [string]$entry.id
$Version = [string]$entry.version
$tools = Get-ToolPaths
Write-Log "===== $App ($Id $Version) ====="

if ($DryRun) {
    Write-Log "[DryRun] would build and publish $Id $Version"
    exit 0
}

# build.ps1 is a child *script* (not a process): its `exit` returns to us with
# $LASTEXITCODE. -PlanEntry carries detect's resolved version/URL/hash so build
# skips probing and the tag stays deterministic.
$global:LASTEXITCODE = 0
& (Join-Path $PSScriptRoot 'build.ps1') -App $App -Force -Verify -CleanStage -PlanEntry $PlanEntry
$buildCode = $LASTEXITCODE
if ($null -eq $buildCode) { $buildCode = 0 }
if ($buildCode -ne 0) {
    Write-Log "$App`: build failed (exit $buildCode); not publishing" 'ERROR'
    exit $buildCode
}

$pkg = Join-Path $tools.OutputDir ("{0}_{1}.paf.exe" -f $Id, $Version)
$mfPath = "$pkg.manifest.json"
if (-not (Test-Path -LiteralPath $pkg)) {
    Write-Log "$App`: expected package missing ($pkg); not publishing" 'ERROR'
    exit 1
}
if (-not (Test-Path -LiteralPath $mfPath)) {
    Write-Log "$App`: build manifest missing ($mfPath); not publishing" 'ERROR'
    exit 1
}
try {
    $mf = Get-Content -LiteralPath $mfPath -Raw -Encoding UTF8 | ConvertFrom-Json
} catch {
    Write-Log "$App`: unreadable build manifest - $_" 'ERROR'
    exit 1
}

# The manifest is authority for the published identity: it is the exact bytes
# we just built and verified. Guard against a plan/manifest version mismatch.
$manifestId = [string]$mf.appId
$manifestVersion = [string]$mf.version
if ($manifestId -ne $Id -or $manifestVersion -ne $Version) {
    Write-Log "$App`: manifest identity $manifestId $manifestVersion != plan $Id $Version; not publishing" 'ERROR'
    exit 1
}
$tag = '{0}-{1}' -f (ConvertTo-TagToken $manifestId), (ConvertTo-TagToken $manifestVersion)
$hash = (Get-FileHash -LiteralPath $pkg -Algorithm SHA256).Hash.ToLowerInvariant()
if ([string]$mf.packageSha256 -ne $hash) {
    Write-Log "$App`: manifest hash does not match the package; not publishing" 'ERROR'
    exit 1
}

# Delete the old Release only after the replacement passed -Verify;
# --cleanup-tag lets `gh release create` start from a clean ref.
$view = Invoke-GhNative -Arguments @('release', 'view', $tag)
if ($view -eq 0) {
    $del = Invoke-GhNative -Arguments @('release', 'delete', $tag, '--yes', '--cleanup-tag') -ShowOutput
    if ($del -ne 0) {
        Write-Log "$App`: could not delete old Release $tag (exit $del)" 'ERROR'
        exit 1
    }
}
$notes = "App: $manifestId`nVersion: $manifestVersion`nTag: $tag`nSource commit: $env:GITHUB_SHA`nSHA256: $hash`n`nPersonal use only by the repository owner; no redistribution or commercial use is granted. Upstream software remains the property of its respective authors. See README disclaimer."
$ghArgs = @('release', 'create', $tag, $pkg, $mfPath) + @(
    '--title', "$manifestId $manifestVersion", '--notes', $notes
)
$created = Invoke-GhNative -Arguments $ghArgs -ShowOutput
if ($created -ne 0) {
    Write-Log "$App`: gh release create failed for $tag (exit $created)" 'ERROR'
    exit 1
}
Write-Log "Published $tag" 'OK'
exit 0
