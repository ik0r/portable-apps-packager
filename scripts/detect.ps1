<#
.SYNOPSIS
  Resolve the latest version of every app, decide whether a fresh build/Release
  is needed, and emit the decision to GITHUB_OUTPUT for later workflow steps.

.DESCRIPTION
  Runs check.ps1 (network version probes), computes a stable tag from the
  sorted app=version set, checks whether a Release with that tag already exists
  (via gh), and - when Force is set - deletes an existing Release to rebuild.

  Outputs two keys to $env:GITHUB_OUTPUT (BOM-less UTF-8):
    tag=<build-<12-hex-fingerprint>>
    should_build=<true|false>

.PARAMETER Force
  Delete an existing Release for this version set before rebuilding.

.NOTES
  check.ps1 ends with `exit 0`, so it MUST be invoked as a child process (&),
  never dot-sourced, or it would exit this script early.

  The GitHub Actions `shell: powershell` wrapper appends
  `if (Test-Path variable:\LASTEXITCODE) { exit $LASTEXITCODE }`, so a handled
  non-zero gh exit would otherwise fail the step. State travels via
  GITHUB_OUTPUT, and the exit code is set explicitly on both paths.
#>
param([switch]$Force)

$ErrorActionPreference = 'Stop'
try {
    $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    # gh and check.ps1 resolve the repo from cwd; do not depend on the caller's.
    Set-Location $repoRoot
    . (Join-Path $PSScriptRoot 'gh-helpers.ps1')

    # 1. Resolve versions for all apps. Child process: check.ps1 calls `exit 0`,
    #    which sets $LASTEXITCODE and returns here without killing this script.
    & (Join-Path $PSScriptRoot 'check.ps1')
    if ($LASTEXITCODE -ne 0) { throw "check.ps1 failed (exit $LASTEXITCODE)" }

    # 2. Load the report. -InputObject + assign-first avoids the PS 5.1 trap
    #    where piping a top-level JSON array to ConvertFrom-Json yields ONE object.
    $jsonText = Get-Content (Join-Path $repoRoot 'logs\check-latest.json') -Raw -Encoding UTF8
    $parsed = ConvertFrom-Json -InputObject $jsonText
    $rows = @($parsed)
    if ($rows.Count -eq 0) { throw 'check.ps1 produced no version rows' }

    # Fail loud on any probe error: never silently skip a broken version probe.
    $bad = @($rows | Where-Object { $_.Latest -eq 'ERR' -or $_.Update -eq '?' })
    if ($bad.Count -gt 0) {
        throw "Version check failed for: $(($bad.App) -join ', ')"
    }

    # 3. Stable fingerprint of the sorted version set (NOT a timestamp: an
    #    unchanged week must produce the same tag so the skip works).
    $signature = (@($rows | ForEach-Object { "$($_.App)=$($_.Latest)" } | Sort-Object) -join ';')
    $sha = [System.Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($signature))
    $fingerprint = ([BitConverter]::ToString($sha)).Replace('-', '').ToLowerInvariant().Substring(0, 12)
    $tag = "build-$fingerprint"

    # 4. gh writes "release not found" to stderr for an absent tag (a NORMAL
    #    first build). Invoke-GhNative keeps that from becoming a terminating
    #    error and returns the real exit code: 0 only when the tag exists.
    $exists = ((Invoke-GhNative -Arguments @('release', 'view', $tag)) -eq 0)

    if ($exists -and $Force) {
        Write-Host "Release $tag exists; force requested - deleting it before rebuild."
        $delCode = Invoke-GhNative -Arguments @('release', 'delete', $tag, '--yes')
        if ($delCode -ne 0) { throw "gh release delete failed (exit $delCode)" }
        $exists = $false
    }

    $shouldBuild = if ($exists) { 'false' } else { 'true' }
    Write-Host "Version signature: $signature"
    Write-Host "Release tag: $tag ; should_build=$shouldBuild"

    # 5. Write all GITHUB_OUTPUT values at once as BOM-less UTF-8 (PS 5.1 >>
    #    emits UTF-16 and breaks output parsing).
    $out = "tag=$tag`nshould_build=$shouldBuild`n"
    [System.IO.File]::AppendAllText($env:GITHUB_OUTPUT, $out, (New-Object System.Text.UTF8Encoding($false)))

    # gh probes leave a non-zero $LASTEXITCODE behind; on the runner that fails
    # the step. State is in GITHUB_OUTPUT, so end explicitly with success.
    exit 0
} catch {
    Write-Host "Detect failed: $_" -ForegroundColor Red
    exit 1
}
