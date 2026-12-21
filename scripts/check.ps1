<#
.SYNOPSIS
  Check all configured apps for newer upstream versions.
.PARAMETER App
  Optional: check a single app config name (without .json).
.PARAMETER RefreshHashes
  Offline: recompute SHA256 of output\*.paf.exe and merge them into the README
  status table. Existing rows are preserved; only matching app rows are updated.
.PARAMETER FromManifests
  With -RefreshHashes, read version/file/SHA256 from output\*.manifest.json
  instead of hashing .paf.exe files. Used by the CI sync job, which has the
  manifests downloaded from Releases but no .paf.exe on its runner.
.PARAMETER Apps
  With -RefreshHashes, comma-separated config Ids to consider. Used by CI so a
  failed build leg's stale checkout manifest cannot refresh a README row.
.PARAMETER PruneMissing
  With -RefreshHashes, delete README rows whose app has no local artifact.
  Off by default: a fresh clone (empty output/) must never wipe the table.
.PARAMETER FailOnUpdate
  Exit with code 1 when any app has an update available or a check error.
  Off by default for interactive use; enable it in scheduled tasks / CI.
.PARAMETER MarkInstalled
  With -App <app>, write this version into that app's InstalledVersion field,
  then merge the README status table. Single source of truth for "installed".
#>
param(
    [string]$App,
    [switch]$RefreshHashes,
    [switch]$FromManifests,
    [switch]$PruneMissing,
    [switch]$FailOnUpdate,
    [string]$MarkInstalled,
    [string]$Apps = ''
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

# Compare-Version now lives in common.ps1 (shared with the version resolvers).

# Get-VersionSortKey lives in common.ps1 (shared with sync-and-commit.ps1).

function Set-InstalledVersion {
    param([string]$AppName, [string]$Version, [object]$Tools)
    $cfgPath = Join-Path $Tools.AppsDir "$AppName\config.json"
    if (-not (Test-Path -LiteralPath $cfgPath)) { throw "App config not found: $cfgPath" }
    # 3D config stores the version at version.installed (nested). Fall back to
    # the legacy top-level InstalledVersion for old checkouts so -MarkInstalled
    # keeps working during a mixed migration.
    $raw = Get-Content -LiteralPath $cfgPath -Raw -Encoding UTF8
    $dimCfg = $raw | ConvertFrom-Json
    if ($dimCfg.PSObject.Properties['version']) {
        Set-ConfigJsonProperty -Path $cfgPath -Property 'installed' -Value $Version
    } else {
        Set-ConfigJsonProperty -Path $cfgPath -Property 'InstalledVersion' -Value $Version
    }
}

function Get-StatusTableBounds {
    param([string[]]$Lines)
    $sep = -1
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        if ($Lines[$i] -match '^\|[-:|]+\|\s*$') { $sep = $i; break }
    }
    if ($sep -lt 1 -or $Lines[$sep - 1] -notmatch '^\|') { throw "README status table not found" }
    $end = $sep + 1
    while ($end -lt $Lines.Count -and $Lines[$end] -match '^\|') { $end++ }
    return @{ Separator = $sep; End = $end }
}

function Read-StatusRows {
    param([string[]]$Lines, [int]$Start)
    $rows = @()
    for ($i = $Start; $i -lt $Lines.Count; $i++) {
        $line = $Lines[$i]
        if ($line -notmatch '^\|') { break }
        if ($line -match '^\|[-:|]+\|') { continue }
        $parts = $line.Split('|')
        if ($parts.Count -lt 6) { continue }
        $cells = @()
        for ($j = 1; $j -lt ($parts.Count - 1); $j++) { $cells += $parts[$j].Trim() }
        if ($cells.Count -lt 4) { continue }
        $file = Split-Path ($cells[2] -replace '^`|`$', '') -Leaf
        $sha = $cells[3] -replace '^`|`$', ''
        if ($file -match '^(.+)_([^_]+)\.paf\.exe$') {
            $id = $Matches[1]; $version = $Matches[2]
        } else {
            $id = $file -replace '\.paf\.exe$', ''; $version = '?'
        }
        $rows += [pscustomobject]@{
            AppId = $id; Name = $cells[0]; Version = $cells[1]
            File = $file; Sha = $sha; LastWriteTime = [datetime]::MinValue
        }
    }
    return $rows
}

function Get-StatusRowFromPackage {
    param([System.IO.FileInfo]$Package, [hashtable]$CfgById, [object]$Tools)
    $hash = Get-FileHashSHA256 $Package.FullName
    $manifestPath = "$($Package.FullName).manifest.json"
    $name = $null; $version = $null; $id = $null
    if (Test-Path -LiteralPath $manifestPath) {
        try {
            $mf = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
            $name = $mf.name; $version = $mf.version; $id = $mf.appId
            if ($mf.packageSha256 -and $mf.packageSha256 -ne $hash) {
                Write-Log "$($Package.Name): manifest hash stale, using computed $hash" 'WARN'
            }
        } catch { }
    }
    if (-not $name -or -not $version -or -not $id) {
        # filename: <AppId>_<version>.paf.exe (BaseName is "<AppId>_<version>.paf")
        $stem = $Package.BaseName -replace '\.paf$', ''
        if ($stem -match '^(.+)_([^_]+)$') {
            if (-not $id) { $id = $Matches[1] }
            if (-not $version) { $version = $Matches[2] }
        } else {
            if (-not $id) { $id = $Package.BaseName }
            if (-not $version) { $version = '?' }
        }
        if (-not $name) { $name = if ($CfgById.ContainsKey($id)) { $CfgById[$id].Name } else { $id } }
        # Backfill a manifest so every artifact has machine-readable provenance
        # without rebuilding the installer. Marked 'backfilled' for honesty.
        $cfg = if ($CfgById.ContainsKey($id)) { $CfgById[$id] } else { $null }
        $backfill = [ordered]@{
            schema = 1; backfilled = $true
            appId = $id; name = $name; version = $version
            buildTime = $Package.LastWriteTime.ToString('o')
            sourceKind = 'unknown'
            upstreamUrl = if ($cfg) { $cfg.CurrentDownloadUrl } else { $null }
            upstreamSha256 = if ($cfg) { $cfg.ExpectedSha256 } else { $null }
            hashOrigin = 'none'
            verified = $null
            packageFile = $Package.Name; packageSha256 = $hash
            toolchainSha256 = @{}
        }
        Write-Utf8NoBom $manifestPath (($backfill | ConvertTo-Json -Depth 6) + "`n")
        Write-Log "Backfilled manifest: $manifestPath"
    }
    return [pscustomobject]@{
        AppId = $id; Name = $name; Version = $version
        File = $Package.Name; Sha = $hash; LastWriteTime = $Package.LastWriteTime
    }
}

# CI sync runners have manifests (downloaded from Releases) but no .paf.exe.
# The manifest already records the package filename and SHA256, so the README
# row can be refreshed without transferring the (large) installer.
function Get-StatusRowFromManifest {
    param([System.IO.FileInfo]$Manifest, [hashtable]$CfgById)
    try {
        $mf = Get-Content -LiteralPath $Manifest.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch {
        Write-Log "Skipping unreadable manifest $($Manifest.Name): $_" 'WARN'
        return $null
    }
    $id = [string]$mf.appId
    $version = [string]$mf.version
    $hash = [string]$mf.packageSha256
    if (-not $id -or -not $version -or -not $hash) { return $null }
    $file = if ($mf.packageFile) { [string]$mf.packageFile } else { "${id}_${version}.paf.exe" }
    $name = if ($mf.name) { [string]$mf.name } elseif ($CfgById.ContainsKey($id)) { $CfgById[$id].Name } else { $id }
    return [pscustomobject]@{
        AppId = $id; Name = $name; Version = $version; File = $file
        Sha = $hash; LastWriteTime = $Manifest.LastWriteTime
    }
}

# Merge data with README rather than rebuilding the whole table: output\ is
# gitignored, so a fresh clone or a single-app build must not erase the other
# recorded rows. Group local artifacts by appId and keep only the newest
# version so stale .paf.exe files cannot produce duplicate rows.
function Update-ReadmeStatus {
    param(
        [object]$Tools,
        [switch]$PruneMissing,
        [switch]$FromManifests,
        [string[]]$AllowedIds = @()
    )
    $readme = Join-Path $Tools.Root 'README.md'
    if (-not (Test-Path -LiteralPath $readme)) { throw "README not found: $readme" }

    # app id -> config (display name, provenance) for manifest fallback/backfill.
    # Read-AppConfig expands the 3D fields so provenance readers below see the
    # same CurrentDownloadUrl / ExpectedSha256 the build engine uses.
    $cfgById = @{}
    foreach ($d in (Get-ChildItem -LiteralPath $Tools.AppsDir -Directory)) {
        $cfgPath = Join-Path $d.FullName 'config.json'
        if (Test-Path -LiteralPath $cfgPath) {
            try {
                $c = Read-AppConfig -AppDir $d.FullName
                if ($c.Id) { $cfgById[$c.Id] = $c }
            } catch { }
        }
    }

    $localRows = @()
    if ($FromManifests) {
        $manifests = @(if (Test-Path -LiteralPath $Tools.OutputDir -PathType Container) {
            Get-ChildItem -LiteralPath $Tools.OutputDir -Filter '*.paf.exe.manifest.json' -File
        })
        if ($manifests.Count -eq 0) {
            if ($PruneMissing) { throw "output\ has no manifest; refusing to prune the README status table" }
            Write-Log "output\ has no manifest; keeping README status table unchanged" 'WARN'
            return
        }
        foreach ($m in $manifests) {
            $r = Get-StatusRowFromManifest -Manifest $m -CfgById $cfgById
            if ($r) { $localRows += $r }
        }
    } else {
        $packages = @(if (Test-Path -LiteralPath $Tools.OutputDir -PathType Container) {
            Get-ChildItem -LiteralPath $Tools.OutputDir -Filter '*.paf.exe' -File
        })
        if ($packages.Count -eq 0) {
            if ($PruneMissing) { throw "output\ has no .paf.exe; refusing to prune the README status table" }
            Write-Log "output\ has no .paf.exe; keeping README status table unchanged" 'WARN'
            return
        }
        foreach ($p in $packages) { $localRows += Get-StatusRowFromPackage -Package $p -CfgById $cfgById -Tools $Tools }
    }

    if ($AllowedIds.Count -gt 0) {
        $keys = @($AllowedIds | ForEach-Object { ([string]$_).ToLowerInvariant() })
        $localRows = @($localRows | Where-Object { $keys -contains ([string]$_.AppId).ToLowerInvariant() })
    }

    $newest = @()
    foreach ($g in ($localRows | Group-Object AppId)) {
        $winner = @($g.Group | Sort-Object -Property @(
            @{ Expression = { Get-VersionSortKey $_.Version }; Descending = $true },
            @{ Expression = { $_.LastWriteTime }; Descending = $true }
        ) | Select-Object -First 1)[0]
        if ($winner.Version -ne $g.Group[0].Version -or $winner.File -ne $g.Group[0].File) {
            Write-Log "Multiple artifacts for $($g.Name); keeping $($winner.File) ($($winner.Version))" 'WARN'
        }
        $newest += $winner
    }
    $localById = @{}
    foreach ($r in $newest) { $localById[$r.AppId] = $r }

    $text = [System.IO.File]::ReadAllText($readme, (New-Object System.Text.UTF8Encoding($false)))
    $nl = if ($text.Contains("`r`n")) { "`r`n" } else { "`n" }
    $trailingNewline = $text.EndsWith("`n")
    $textLines = @($text -split '\r?\n')
    $bounds = Get-StatusTableBounds -Lines $textLines
    $existingRows = @(Read-StatusRows -Lines $textLines -Start ($bounds.Separator + 1))

    $merged = @{}
    foreach ($r in $existingRows) { $merged[$r.AppId] = $r }
    if ($PruneMissing) {
        $merged = @{}
    }
    foreach ($kv in $localById.GetEnumerator()) { $merged[$kv.Key] = $kv.Value }

    $dataLines = @()
    foreach ($r in @($merged.Values | Sort-Object Name)) {
        $dataLines += "| $($r.Name) | $($r.Version) | ``output\$($r.File)`` | ``$($r.Sha)`` |"
    }

    $newLines = @()
    $newLines += $textLines[0..$bounds.Separator]
    $newLines += $dataLines
    if ($bounds.End -lt $textLines.Count) { $newLines += $textLines[$bounds.End..($textLines.Count - 1)] }
    $newText = $newLines -join $nl
    # -split keeps a trailing empty element for a file ending in one newline;
    # only add a newline when that element is absent.
    if ($trailingNewline -and $newLines.Count -gt 0 -and $newLines[-1] -ne '') { $newText += $nl }
    if ($newText -ne $text) {
        Write-Utf8NoBom $readme $newText
        Write-Log "README status table merged: $($dataLines.Count) row(s), $($newest.Count) local artifact(s)" 'OK'
    } else {
        Write-Log "README status table already current ($($dataLines.Count) row(s), $($newest.Count) local artifact(s))"
    }
}

function Invoke-CheckMain {
    $tools = Get-ToolPaths
    New-Item -ItemType Directory -Path $tools.LogsDir -Force | Out-Null
    $script:LogFile = Join-Path $tools.LogsDir ('check-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.log')

    if ($MarkInstalled) {
        if (-not $App) { throw "-MarkInstalled requires -App <name>" }
        Set-InstalledVersion -AppName $App -Version $MarkInstalled -Tools $tools
        Update-ReadmeStatus -Tools $tools -PruneMissing:$PruneMissing
        # Explicit exit code: callers relay $LASTEXITCODE and a stale value from
        # an earlier native command would otherwise look like a failure.
        exit 0
    }

    if ($RefreshHashes) {
        $allowedIds = @()
        if ($Apps) {
            $allowedIds = @($Apps -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        }
        Update-ReadmeStatus -Tools $tools -PruneMissing:$PruneMissing -FromManifests:$FromManifests -AllowedIds $allowedIds
        exit 0
    }

    $appDirs = Get-AppDirs -Name $App
    $rows = @()
    foreach ($appDir in $appDirs) {
        $id = $appDir.Name
        $installed = $null
        # Config validation can throw (Assert-AppConfig). Keep it in the try so
        # one bad app config does not abort the whole check run.
        try {
            $c = Read-AppConfig -AppDir $appDir.FullName
            $id = $c.Id
            $installed = $c.InstalledVersion
            $latest = Resolve-VersionSource -Config $c -VersionOnly
            $need = Compare-Version $latest.Version $installed
            $rows += [pscustomobject]@{
                App = $id
                Installed = $installed
                Latest = $latest.Version
                Update = if ($need) { 'YES' } else { 'no' }
                Released = $latest.ReleaseDate
            }
            Write-Log "$id`: installed=$installed latest=$($latest.Version) update=$need"
        } catch {
            Write-Log "$id`: ERROR - $_" 'ERROR'
            $rows += [pscustomobject]@{ App = $id; Installed = $installed; Latest = 'ERR'; Update = '?'; Released = $_ }
        }
    }

    Write-Host ""
    $rows | Format-Table -AutoSize | Out-Host
    $rows | ConvertTo-Json | Out-File (Join-Path $tools.LogsDir 'check-latest.json') -Encoding UTF8
    Write-Log "Report written to logs\check-latest.json"

    if ($FailOnUpdate) {
        $attention = @($rows | Where-Object { $_.Update -eq 'YES' -or $_.Update -eq '?' })
        if ($attention.Count -gt 0) {
            Write-Log "$($attention.Count) app(s) need attention: $(($attention.App) -join ', ')" 'ERROR'
            exit 1
        }
    }
    exit 0
}

# Dot-sourcing (tests) only loads the functions; direct invocation runs main.
# $script:SkipMain is an extra safety valve for test harnesses.
if ($MyInvocation.InvocationName -ne '.' -and -not $script:SkipMain) { Invoke-CheckMain }
