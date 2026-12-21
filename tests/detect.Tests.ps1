# Incremental-build decision tests (no network, no build).
# Covers the fingerprint inputs that drive per-app Release tags and the
# sync-only self-heal predicate used after a partial CI failure.
Describe 'Get-AppBuildFingerprint' {
    It 'changes when git-tracked files\ bytes change' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $dir = New-ConfigFixture
        try {
            New-Item -ItemType Directory -Path (Join-Path $dir 'files') -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $dir 'files\Fixture.exe') -Value 'v1' -Encoding ascii
            $first = Get-AppBuildFingerprint -AppDir $dir
            Set-Content -LiteralPath (Join-Path $dir 'files\Fixture.exe') -Value 'v2' -Encoding ascii
            $second = Get-AppBuildFingerprint -AppDir $dir
            if ($first -eq $second) { throw 'files\ change did not alter the fingerprint' }
        } finally { Remove-TestPath $dir }
    }

    It 'ignores the CI-written version.installed value' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $dir = New-ConfigFixture
        try {
            $before = Get-AppBuildFingerprint -AppDir $dir
            $path = Join-Path $dir 'config.json'
            $text = Get-Content -LiteralPath $path -Raw -Encoding UTF8
            $text = $text -replace '"installed": "1\.0\.0"', '"installed": "9.9.9"'
            # WriteAllText avoids Set-Content's extra trailing newline (and BOM),
            # which would otherwise change the fingerprint for unrelated reasons.
            [System.IO.File]::WriteAllText($path, $text, (New-Object System.Text.UTF8Encoding($false)))
            $after = Get-AppBuildFingerprint -AppDir $dir
            Assert-Equal $after $before 'installed write-back must not invalidate a tag'
        } finally { Remove-TestPath $dir }
    }
}

Describe 'ConvertTo-TagToken' {
    It 'keeps versions readable and strips illegal tag characters' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        Assert-Equal (ConvertTo-TagToken '2.4-rc07') '2.4-rc07' 'version token'
        Assert-Equal (ConvertTo-TagToken 'HFS 2 Portable') 'HFS-2-Portable' 'name token'
    }
}

Describe 'ConvertFrom-JsonArray' {
    It 'expands a top-level JSON array into one element per object (Windows PowerShell 5.1)' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $json = '[{"id":"a","tag":"t1"},{"id":"b","tag":"t2"},{"id":"c","tag":"t3"}]'
        $arr = @(ConvertFrom-JsonArray -Json $json)
        Assert-Equal $arr.Count 3 'each object must be its own element'
        Assert-Equal $arr[0].id 'a' 'first element id'
        Assert-Equal $arr[2].tag 't3' 'last element tag'
    }

    It 'returns an empty array for empty or blank input' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        Assert-Equal @(ConvertFrom-JsonArray -Json '[]').Count 0 'empty JSON array'
        Assert-Equal @(ConvertFrom-JsonArray -Json '').Count 0 'blank string'
    }
}

Describe 'Test-AppNeedsSync' {
    It 'detects a missing manifest, a stale installed version and stale inputs' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $dir = New-ConfigFixture
        $out = Join-Path $env:TEMP ('pap_sync_' + [guid]::NewGuid().ToString('N'))
        try {
            New-Item -ItemType Directory -Path $out -Force | Out-Null
            $cfg = Read-AppConfig -AppDir $dir
            $inputs = Get-AppInputHashes -AppDir $dir
            # These are the keys Get-AppInputHashes really returns. The old
            # fixture used '-Sha256' suffixed keys, wrote $null into every
            # manifest field, and hid the lookup bug from the whole suite.
            # (Values may legitimately be $null for absent directories; what
            # matters here is that the unsuffixed key exists.)
            foreach ($k in @('config', 'resources', 'icons', 'hooks', 'files', 'engine')) {
                if (-not $inputs.Contains($k)) { throw "Get-AppInputHashes has no '$k' key" }
            }

            if (-not (Test-AppNeedsSync -Config $cfg -Version '1.0.0' -InputHashes $inputs -OutputDir $out)) {
                throw 'missing manifest must require a sync'
            }

            $mf = [ordered]@{
                appId = 'FixturePortable'; version = '1.0.0'
                buildFingerprint = Get-InputHashFingerprint -InputHashes $inputs
                buildInputsSha256 = [ordered]@{
                    resourcesSha256 = $inputs['resources']
                    iconsSha256 = $inputs['icons']
                    hooksSha256 = $inputs['hooks']
                    filesSha256 = $inputs['files']
                }
            }
            Set-Content -LiteralPath (Join-Path $out 'FixturePortable_1.0.0.paf.exe.manifest.json') `
                -Value ($mf | ConvertTo-Json -Depth 6) -Encoding UTF8
            if (Test-AppNeedsSync -Config $cfg -Version '1.0.0' -InputHashes $inputs -OutputDir $out) {
                throw 'current manifest must not require a sync'
            }

            $staleCfg = $cfg | Add-Member -NotePropertyName 'InstalledVersion' -NotePropertyValue '0.9' -Force -PassThru
            if (-not (Test-AppNeedsSync -Config $staleCfg -Version '1.0.0' -InputHashes $inputs -OutputDir $out)) {
                throw 'installed version behind the Release must require a sync'
            }

            $staleInputs = [ordered]@{}
            foreach ($k in $inputs.Keys) { $staleInputs[$k] = $inputs[$k] }
            $staleInputs['files'] = '0' * 64
            if (-not (Test-AppNeedsSync -Config $cfg -Version '1.0.0' -InputHashes $staleInputs -OutputDir $out)) {
                throw 'changed files hash must require a sync'
            }
        } finally {
            Remove-TestPath $dir
            Remove-TestPath $out
        }
    }

    It 'detects a stale build fingerprint even when the four dir hashes match' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $dir = New-ConfigFixture
        $out = Join-Path $env:TEMP ('pap_sync_' + [guid]::NewGuid().ToString('N'))
        try {
            New-Item -ItemType Directory -Path $out -Force | Out-Null
            $cfg = Read-AppConfig -AppDir $dir
            $inputs = Get-AppInputHashes -AppDir $dir
            $mfPath = Join-Path $out 'FixturePortable_1.0.0.paf.exe.manifest.json'
            $mf = [ordered]@{
                appId = 'FixturePortable'; version = '1.0.0'; buildFingerprint = '0' * 64
                buildInputsSha256 = [ordered]@{
                    resourcesSha256 = $inputs['resources']; iconsSha256 = $inputs['icons']
                    hooksSha256 = $inputs['hooks']; filesSha256 = $inputs['files']
                }
            }
            Set-Content -LiteralPath $mfPath -Value ($mf | ConvertTo-Json -Depth 6) -Encoding UTF8
            # Simulates a config/engine-only rebuild: version and dir hashes are
            # unchanged but the published Release came from different inputs.
            if (-not (Test-AppNeedsSync -Config $cfg -Version '1.0.0' -InputHashes $inputs -OutputDir $out)) {
                throw 'stale fingerprint must require a sync-only repair'
            }
            $mf['buildFingerprint'] = Get-InputHashFingerprint -InputHashes $inputs
            Set-Content -LiteralPath $mfPath -Value ($mf | ConvertTo-Json -Depth 6) -Encoding UTF8
            if (Test-AppNeedsSync -Config $cfg -Version '1.0.0' -InputHashes $inputs -OutputDir $out) {
                throw 'matching fingerprint must not require a sync'
            }
        } finally {
            Remove-TestPath $dir
            Remove-TestPath $out
        }
    }

    It 'reaches SKIP with a real manifest whose buildInputsSha256 fields are non-null' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $dir = New-ConfigFixture
        $out = Join-Path $env:TEMP ('pap_real_' + [guid]::NewGuid().ToString('N'))
        try {
            foreach ($sub in @('resources', 'icons', 'hooks', 'files')) {
                New-Item -ItemType Directory -Path (Join-Path $dir $sub) -Force | Out-Null
                Set-Content -LiteralPath (Join-Path $dir "$sub\sample.txt") -Value "sample-$sub" -Encoding ascii
            }
            New-Item -ItemType Directory -Path $out -Force | Out-Null
            $inputs = Get-AppInputHashes -AppDir $dir
            foreach ($k in @('config', 'resources', 'icons', 'hooks', 'files', 'engine')) {
                if (-not $inputs[$k]) { throw "Get-AppInputHashes returned no non-empty '$k' hash" }
            }
            $cfg = Read-AppConfig -AppDir $dir
            $mf = [ordered]@{
                appId = 'FixturePortable'; version = '1.0.0'
                buildFingerprint = Get-InputHashFingerprint -InputHashes $inputs
                buildInputsSha256 = [ordered]@{
                    configSha256    = $inputs['config']
                    resourcesSha256 = $inputs['resources']
                    iconsSha256     = $inputs['icons']
                    hooksSha256     = $inputs['hooks']
                    filesSha256     = $inputs['files']
                }
            }
            Set-Content -LiteralPath (Join-Path $out 'FixturePortable_1.0.0.paf.exe.manifest.json') `
                -Value ($mf | ConvertTo-Json -Depth 6) -Encoding UTF8
            if (Test-AppNeedsSync -Config $cfg -Version '1.0.0' -InputHashes $inputs -OutputDir $out) {
                throw 'a real manifest with a matching fingerprint must reach SKIP, not endless SYNC-ONLY'
            }
        } finally {
            Remove-TestPath $dir
            Remove-TestPath $out
        }
    }
}

Describe 'Get-AppDecision' {
    It 'force rebuilds an existing up-to-date Release instead of skipping it' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        Assert-Equal (Get-AppDecision -ReleaseExists $true -NeedsSync $false -Force $false) 'skip' 'up-to-date app'
        Assert-Equal (Get-AppDecision -ReleaseExists $true -NeedsSync $false -Force $true) 'build' 'forced up-to-date app'
        Assert-Equal (Get-AppDecision -ReleaseExists $true -NeedsSync $true -Force $false) 'sync' 'stale app'
        Assert-Equal (Get-AppDecision -ReleaseExists $false -NeedsSync $false -Force $false) 'build' 'new app'
    }
}

Describe 'Get-LatestManifestByApp' {
    It 'keeps the newest manifest when an upgrade leaves two versions in output' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $out = Join-Path $env:TEMP ('pap_mfs_' + [guid]::NewGuid().ToString('N'))
        try {
            New-Item -ItemType Directory -Path $out -Force | Out-Null
            foreach ($v in @('1.2.3', '1.2.4', '1.2.10')) {
                $mf = [ordered]@{
                    appId = 'FixturePortable'; version = $v
                    packageFile = "FixturePortable_$v.paf.exe"; packageSha256 = ('a' * 64)
                }
                Set-Content -LiteralPath (Join-Path $out "FixturePortable_$v.paf.exe.manifest.json") `
                    -Value ($mf | ConvertTo-Json -Depth 6) -Encoding UTF8
            }
            $byId = Get-LatestManifestByApp -Path $out
            Assert-Equal $byId.Count 1 'one winner per appId'
            Assert-Equal $byId['FixturePortable'].Version '1.2.10' 'numeric version order, not lexical'

            $filtered = Get-LatestManifestByApp -Path $out -AllowedIds @('OtherPortable')
            Assert-Equal $filtered.Count 0 'unselected apps are ignored'
        } finally {
            Remove-TestPath $out
        }
    }

    It 'removes non-downloaded manifests so a version rollback can win' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $out = Join-Path $env:TEMP ('pap_mfs_' + [guid]::NewGuid().ToString('N'))
        try {
            New-Item -ItemType Directory -Path $out -Force | Out-Null
            foreach ($v in @('2.0', '1.9')) {
                $mf = [ordered]@{ appId = 'FixturePortable'; version = $v; packageFile = "FixturePortable_$v.paf.exe"; packageSha256 = ('a' * 64) }
                Set-Content -LiteralPath (Join-Path $out "FixturePortable_$v.paf.exe.manifest.json") `
                    -Value ($mf | ConvertTo-Json -Depth 6) -Encoding UTF8
            }
            $removed = @(Remove-OtherManifests -OutputDir $out -AppId 'FixturePortable' -KeepFileName 'FixturePortable_1.9.paf.exe.manifest.json')
            if (@($removed | Where-Object { $_ -eq 'FixturePortable_2.0.paf.exe.manifest.json' }).Count -ne 1) {
                throw 'the higher-version manifest left in the checkout must be removed'
            }
            $byId = Get-LatestManifestByApp -Path $out
            Assert-Equal $byId['FixturePortable'].Version '1.9' 'downloaded version must be authoritative'
        } finally {
            Remove-TestPath $out
        }
    }
}

Describe 'Tracked archiveCache fingerprint' {
    It 'stays stable when build replaces the version-keyed ZIP' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $json = @'
{
  "Id": "FixturePortable", "Name": "Fixture", "AppDirName": "Fixture",
  "Category": "Utilities", "License": { "Shareable": true, "OpenSource": false, "Freeware": true, "CommercialUse": true },
  "version": { "probe": "fixed", "installed": "1.0.0" },
  "bytes": { "source": "archiveCache", "url": "https://example.invalid/Fixture.zip", "path": "files\\Fixture-{version}.zip" },
  "shape": { "type": "archive", "mainExe": "Fixture.exe" }
}
'@
        $dir = New-ConfigFixture -Json $json
        $out = Join-Path $env:TEMP ('pap_cache_' + [guid]::NewGuid().ToString('N'))
        try {
            New-Item -ItemType Directory -Path (Join-Path $dir 'files') -Force | Out-Null
            New-Item -ItemType Directory -Path $out -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $dir 'files\Fixture-1.0.0.zip') -Value 'old' -Encoding ascii
            Set-Content -LiteralPath (Join-Path $dir 'files\Fixture-1.0.0.zip.sha256') -Value ('a' * 64) -Encoding ascii
            $inputs = Get-AppInputHashes -AppDir $dir
            $fp = Get-InputHashFingerprint -InputHashes $inputs

            # build runner fetches 2.0 and removes the old versioned cache.
            Set-Content -LiteralPath (Join-Path $dir 'files\Fixture-2.0.0.zip') -Value 'new' -Encoding ascii
            Set-Content -LiteralPath (Join-Path $dir 'files\Fixture-2.0.0.zip.sha256') -Value ('b' * 64) -Encoding ascii
            Remove-Item -LiteralPath (Join-Path $dir 'files\Fixture-1.0.0.zip') -Force
            Remove-Item -LiteralPath (Join-Path $dir 'files\Fixture-1.0.0.zip.sha256') -Force
            $after = Get-AppInputHashes -AppDir $dir
            Assert-Equal (Get-InputHashFingerprint -InputHashes $after) $fp 'tag and manifest fingerprint must agree pre/post download'

            # A manifest recorded at build time with those inputs must not make
            # the old-cache checkout look stale forever.
            $cfg = Read-AppConfig -AppDir $dir
            $mf = [ordered]@{
                appId = 'FixturePortable'; version = '1.0.0'; buildFingerprint = $fp
                buildInputsSha256 = [ordered]@{
                    resourcesSha256 = $inputs['resources']; iconsSha256 = $inputs['icons']
                    hooksSha256 = $inputs['hooks']; filesSha256 = $inputs['files']
                }
            }
            Set-Content -LiteralPath (Join-Path $out 'FixturePortable_1.0.0.paf.exe.manifest.json') `
                -Value ($mf | ConvertTo-Json -Depth 6) -Encoding UTF8
            if (Test-AppNeedsSync -Config $cfg -Version '1.0.0' -InputHashes $after -OutputDir $out) {
                throw 'version-keyed cache swap must not cause a permanent sync-only loop'
            }
        } finally {
            Remove-TestPath $dir
            Remove-TestPath $out
        }
    }

    It 'restores a tracked version-keyed cache from the Release manifest' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $json = @'
{
  "Id": "FixturePortable", "Name": "Fixture", "AppDirName": "Fixture",
  "Category": "Utilities", "License": { "Shareable": true, "OpenSource": false, "Freeware": true, "CommercialUse": true },
  "version": { "probe": "fixed", "installed": "1.0.0" },
  "bytes": { "source": "archiveCache", "url": "https://example.invalid/Fixture.zip", "path": "files\\Fixture-{version}.zip" },
  "shape": { "type": "archive", "mainExe": "Fixture.exe" }
}
'@
        $root = Join-Path $env:TEMP ('pap_restore_' + [guid]::NewGuid().ToString('N'))
        $appDir = Join-Path $root 'apps\Fixture'
        try {
            New-Item -ItemType Directory -Path (Join-Path $appDir 'files') -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $appDir 'config.json') -Value $json -Encoding UTF8
            $newZip = Join-Path $appDir 'files\Fixture-1.0.0.zip'
            Set-Content -LiteralPath $newZip -Value 'new-bytes' -Encoding ascii
            $sha = Get-FileHashSHA256 $newZip
            Set-Content -LiteralPath "$newZip.sha256" -Value $sha -Encoding ascii
            Set-Content -LiteralPath (Join-Path $appDir 'files\Fixture-0.9.zip') -Value 'old-bytes' -Encoding ascii
            Set-Content -LiteralPath (Join-Path $appDir 'files\Fixture-0.9.zip.sha256') -Value ('a' * 64) -Encoding ascii

            $cfg = Read-AppConfig -AppDir $appDir
            $tools = [pscustomobject]@{ Root = $root; AppsDir = (Join-Path $root 'apps') }
            $mf = [pscustomobject]@{ upstreamUrl = 'https://example.invalid/Fixture.zip'; upstreamSha256 = $sha }
            $changed = @(Restore-TrackedArchiveCache -Config $cfg -Version '1.0.0' -Manifest $mf -Tools $tools)
            if (Test-Path -LiteralPath (Join-Path $appDir 'files\Fixture-0.9.zip')) {
                throw 'old versioned cache must be removed during restore'
            }
            if (-not (Test-Path -LiteralPath $newZip)) { throw 'current versioned cache must be kept' }
            if (@($changed | Where-Object { $_ -eq 'apps/Fixture/files/Fixture-0.9.zip' }).Count -ne 1) {
                throw 'removed cache must be reported as a repo-relative path so git can commit the deletion'
            }
            if (@($changed | Where-Object { $_ -match '^[^/]+\.zip$' }).Count -ne 0) {
                throw 'restore must not report bare filenames (would stage the wrong files)'
            }
        } finally {
            Remove-TestPath $root
        }
    }

    It 'skips a tracked cache restore when upstream bytes drifted from the manifest SHA' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $json = @'
{
  "Id": "FixturePortable", "Name": "Fixture", "AppDirName": "Fixture",
  "Category": "Utilities", "License": { "Shareable": true, "OpenSource": false, "Freeware": true, "CommercialUse": true },
  "version": { "probe": "fixed", "installed": "1.0.0" },
  "bytes": { "source": "archiveCache", "url": "https://example.invalid/Fixture.zip", "path": "files\\Fixture-{version}.zip" },
  "shape": { "type": "archive", "mainExe": "Fixture.exe" }
}
'@
        $root = Join-Path $env:TEMP ('pap_drift_' + [guid]::NewGuid().ToString('N'))
        $appDir = Join-Path $root 'apps\Fixture'
        try {
            New-Item -ItemType Directory -Path (Join-Path $appDir 'files') -Force | Out-Null
            New-Item -ItemType Directory -Path (Join-Path $root 'source') -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $appDir 'config.json') -Value $json -Encoding UTF8
            $sourceZip = Join-Path $root 'source\Fixture.zip'
            Set-Content -LiteralPath $sourceZip -Value 'newer-upstream-bytes' -Encoding ascii

            $cfg = Read-AppConfig -AppDir $appDir
            $tools = [pscustomobject]@{ Root = $root; AppsDir = (Join-Path $root 'apps') }
            $mf = [pscustomobject]@{ upstreamUrl = ([uri]$sourceZip).AbsoluteUri; upstreamSha256 = ('0' * 64) }
            $changed = @(Restore-TrackedArchiveCache -Config $cfg -Version '1.0.0' -Manifest $mf -Tools $tools)
            if ($changed.Count -ne 0) { throw 'a failed restore must not report cache changes' }
            if (Test-Path -LiteralPath (Join-Path $appDir 'files\Fixture-1.0.0.zip')) {
                throw 'drifted bytes must not be written into the tracked cache'
            }
        } finally {
            Remove-TestPath $root
        }
    }
}
