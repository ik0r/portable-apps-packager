# Pure-function regression tests (Pester v3 compatible, no network/build).
# Run: Invoke-Pester .\tests
$repoRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $repoRoot 'scripts\common.ps1')

Describe 'Get-SemVer' {
    It 'extracts dotted versions from v-prefixed tags' {
        Get-SemVer 'v1.2.3' | Should Be '1.2.3'
    }
    It 'extracts numeric core from rc/nightly tags (fix: 2.4-rc07)' {
        Get-SemVer '2.4-rc07' | Should Be '2.4'
        Get-SemVer '2026.11.1-desktop' | Should Be '2026.11.1'
    }
    It 'handles plain versions' {
        Get-SemVer '1.10.0' | Should Be '1.10.0'
    }
}

Describe 'ConvertTo-PackageVersion' {
    It 'pads short versions to 4 parts' {
        ConvertTo-PackageVersion '6.29' | Should Be '6.29.0.0'
        ConvertTo-PackageVersion '1.27.0' | Should Be '1.27.0.0'
    }
    It 'keeps four-part versions and truncates longer ones' {
        ConvertTo-PackageVersion '1.2.3.4' | Should Be '1.2.3.4'
        ConvertTo-PackageVersion '1.2.3.4.5' | Should Be '1.2.3.4'
    }
}

Describe 'Read-AppConfig normalization' {
    $tmp = Join-Path $env:TEMP ('pap_cfg_' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmp -Force | Out-Null
    try {
        $cfgPath = Join-Path $tmp 'config.json'
        @'
{
  "Id": "TestPortable", "Name": "Test", "AppDirName": "Test", "MainExe": "t.exe",
  "Category": "Utilities", "License": {"Shareable": true, "OpenSource": false, "Freeware": true, "CommercialUse": true},
  "VersionSource": {"Type": "Manual"},
  "InstalledVersion": "1.0",
  "DataDirectories": ["data", {"Name": "DeskflowSettings", "Target": "settings"}],
  "SeedDataFiles": ["settings\\a.conf", {"From": "x", "To": "y"}]
}
'@ | Set-Content -LiteralPath $cfgPath -Encoding UTF8

        It 'normalizes string DataDirectories to {Name,Target}' {
            $c = Read-AppConfig -AppDir $tmp
            $c.DataDirectories[0].Name | Should Be 'data'
            $c.DataDirectories[0].Target | Should Be 'data'
            $c.DataDirectories[1].Name | Should Be 'DeskflowSettings'
            $c.DataDirectories[1].Target | Should Be 'settings'
        }
        It 'normalizes string SeedDataFiles to {From,To}' {
            $c = Read-AppConfig -AppDir $tmp
            $c.SeedDataFiles[0].From | Should Be 'settings\a.conf'
            $c.SeedDataFiles[0].To | Should Be 'settings\a.conf'
            $c.SeedDataFiles[1].From | Should Be 'x'
        }
        It 'rejects an invalid Category' {
            (Get-Content -LiteralPath $cfgPath -Raw) -replace '"Category": "Utilities"', '"Category": "Graphics & Media"' | Set-Content -LiteralPath $cfgPath -Encoding UTF8
            { Read-AppConfig -AppDir $tmp } | Should Throw
            (Get-Content -LiteralPath $cfgPath -Raw) -replace '"Category": "Graphics & Media"', '"Category": "Utilities"' | Set-Content -LiteralPath $cfgPath -Encoding UTF8
        }
    } finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'Get-FileHashSHA256' {
    It 'matches a known SHA256' {
        $tmp = Join-Path $env:TEMP ('pap_hash_' + [guid]::NewGuid().ToString('N'))
        try {
            [System.IO.File]::WriteAllText($tmp, 'abc')
            # SHA256("abc") = ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad
            Get-FileHashSHA256 $tmp | Should Be 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad'
        } finally {
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
        }
    }
}
