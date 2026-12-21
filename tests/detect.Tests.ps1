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

Describe 'Test-AppNeedsSync' {
    It 'detects a missing manifest, a stale installed version and stale inputs' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $dir = New-ConfigFixture
        $out = Join-Path $env:TEMP ('pap_sync_' + [guid]::NewGuid().ToString('N'))
        try {
            New-Item -ItemType Directory -Path $out -Force | Out-Null
            $cfg = Read-AppConfig -AppDir $dir
            $inputs = Get-AppInputHashes -AppDir $dir

            if (-not (Test-AppNeedsSync -Config $cfg -Version '1.0.0' -InputHashes $inputs -OutputDir $out)) {
                throw 'missing manifest must require a sync'
            }

            $mf = [ordered]@{
                appId = 'FixturePortable'; version = '1.0.0'
                buildFingerprint = Get-InputHashFingerprint -InputHashes $inputs
                buildInputsSha256 = [ordered]@{
                    resourcesSha256 = $inputs['resourcesSha256']
                    iconsSha256 = $inputs['iconsSha256']
                    hooksSha256 = $inputs['hooksSha256']
                    filesSha256 = $inputs['filesSha256']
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
            $staleInputs['filesSha256'] = '0' * 64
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
                    resourcesSha256 = $inputs['resourcesSha256']; iconsSha256 = $inputs['iconsSha256']
                    hooksSha256 = $inputs['hooksSha256']; filesSha256 = $inputs['filesSha256']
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
}
