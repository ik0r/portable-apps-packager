# Pure-function regression tests (no network/build).
# Assertions use plain PowerShell throws so the specs run under Pester 3 and 5.
# Helpers are dot-sourced INSIDE each It: Pester 5 gives every It a fresh scope.
Describe 'Get-SemVer' {
    It 'extracts dotted versions from v-prefixed tags' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        Assert-Equal (Get-SemVer 'v1.2.3') '1.2.3' 'v-prefixed version'
    }
    It 'extracts numeric core from rc/nightly tags (fix: 2.4-rc07)' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        Assert-Equal (Get-SemVer '2.4-rc07') '2.4' 'rc version'
        Assert-Equal (Get-SemVer '2026.11.1-desktop') '2026.11.1' 'desktop tag'
    }
    It 'handles plain versions' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        Assert-Equal (Get-SemVer '1.10.0') '1.10.0' 'plain version'
    }
}

Describe 'ConvertTo-PackageVersion' {
    It 'pads short versions to 4 parts' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        Assert-Equal (ConvertTo-PackageVersion '6.29') '6.29.0.0' 'short version'
        Assert-Equal (ConvertTo-PackageVersion '1.27.0') '1.27.0.0' 'three-part version'
    }
    It 'keeps four-part versions and truncates longer ones' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        Assert-Equal (ConvertTo-PackageVersion '1.2.3.4') '1.2.3.4' 'four-part version'
        Assert-Equal (ConvertTo-PackageVersion '1.2.3.4.5') '1.2.3.4' 'long version'
    }
}

Describe 'Read-AppConfig normalization' {
    It 'normalizes shorthand DataDirectories to {Name, Target}' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $tmp = $null
        try {
            $json = $baseConfig.Replace('"ExpectedSha256": ""', '"DataDirectories": ["data"], "ExpectedSha256": ""')
            $tmp = New-ConfigFixture -Json $json
            $cfg = Read-AppConfig -AppDir $tmp
            Assert-Equal $cfg.DataDirectories.Count 1 'one mapping'
            Assert-Equal $cfg.DataDirectories[0].Name 'data' 'mapping name'
            Assert-Equal $cfg.DataDirectories[0].Target 'data' 'mapping target'
        } finally { Remove-TestPath $tmp }
    }
    It 'normalizes shorthand SeedDataFiles to {From, To}' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $tmp = $null
        try {
            $json = $baseConfig.Replace('"ExpectedSha256": ""', '"SeedDataFiles": ["settings\\Deskflow.conf"], "ExpectedSha256": ""')
            $tmp = New-ConfigFixture -Json $json
            $cfg = Read-AppConfig -AppDir $tmp
            Assert-Equal $cfg.SeedDataFiles[0].From 'settings\Deskflow.conf' 'seed source'
            Assert-Equal $cfg.SeedDataFiles[0].To 'settings\Deskflow.conf' 'seed target'
        } finally { Remove-TestPath $tmp }
    }
    It 'rejects an illegal Category at config load time' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $tmp = $null
        try {
            $json = $baseConfig.Replace('"Category": "Utilities"', '"Category": "Graphics & Media"')
            $tmp = New-ConfigFixture -Json $json
            $threw = $false
            try { Read-AppConfig -AppDir $tmp } catch { $threw = $true }
            Assert-Equal $threw $true 'illegal Category must throw'
        } finally { Remove-TestPath $tmp }
    }
}

Describe 'Assert-AppConfig field validation' {
    It 'rejects a malformed ExpectedSha256 before any download' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $tmp = $null
        try {
            $json = $baseConfig.Replace('"ExpectedSha256": ""', '"ExpectedSha256": "abc123"')
            $tmp = New-ConfigFixture -Json $json
            $threw = $false
            try { Read-AppConfig -AppDir $tmp } catch { $threw = $true }
            Assert-Equal $threw $true 'malformed ExpectedSha256 must throw'
        } finally { Remove-TestPath $tmp }
    }
    It 'requires VersionUrl and VersionRegex for UrlHtml/UrlYaml sources' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $tmp = $null
        try {
            $json = $baseConfig.Replace('"VersionSource": { "Type": "Manual" }', '"VersionSource": { "Type": "UrlHtml" }')
            $tmp = New-ConfigFixture -Json $json
            $threw = $false
            try { Read-AppConfig -AppDir $tmp } catch { $threw = $true }
            Assert-Equal $threw $true 'missing VersionUrl/VersionRegex must throw'
        } finally { Remove-TestPath $tmp }
    }
}

Describe 'Get-DirectoryTreeSha256' {
    It 'is stable across creation order and ignores .gitkeep' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $a = $null; $b = $null
        try {
            $a = Join-Path $env:TEMP ('pap_tree_a_' + [guid]::NewGuid().ToString('N'))
            $b = Join-Path $env:TEMP ('pap_tree_b_' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path (Join-Path $a 'sub') -Force | Out-Null
            New-Item -ItemType Directory -Path (Join-Path $b 'sub') -Force | Out-Null
            # Deliberately create files in opposite orders.
            [System.IO.File]::WriteAllText((Join-Path $a 'a.txt'), 'alpha')
            [System.IO.File]::WriteAllText((Join-Path $a 'sub\b.txt'), 'beta')
            [System.IO.File]::WriteAllText((Join-Path $b 'sub\b.txt'), 'beta')
            [System.IO.File]::WriteAllText((Join-Path $b 'a.txt'), 'alpha')
            [System.IO.File]::WriteAllText((Join-Path $a '.gitkeep'), '')
            [System.IO.File]::WriteAllText((Join-Path $b '.gitkeep'), 'different note')
            Assert-Equal (Get-DirectoryTreeSha256 $a) (Get-DirectoryTreeSha256 $b) 'hash must ignore order and .gitkeep'
            [System.IO.File]::WriteAllText((Join-Path $b 'extra.txt'), 'extra')
            if ((Get-DirectoryTreeSha256 $a) -eq (Get-DirectoryTreeSha256 $b)) {
                throw 'tree hash must change when a real file is added'
            }
        } finally { Remove-TestPath $a; Remove-TestPath $b }
    }
}

Describe 'Get-FileHashSHA256' {
    It 'matches a known SHA256' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $tmp = $null
        try {
            $tmp = Join-Path $env:TEMP ('pap_hash_' + [guid]::NewGuid().ToString('N'))
            [System.IO.File]::WriteAllText($tmp, 'abc')
            # SHA256("abc") = ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad
            Assert-Equal (Get-FileHashSHA256 $tmp) 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad' 'known hash'
        } finally { Remove-TestPath $tmp }
    }
}
