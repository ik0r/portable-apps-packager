# Pure-function regression tests (no network/build).
# Assertions use plain PowerShell throws so the specs run under Pester 3 and 5.
$repoRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $repoRoot 'scripts\common.ps1')

function Assert-Equal {
    param($Actual, $Expected, [string]$Message)
    if ($Actual -ne $Expected) { throw "$Message (expected '$Expected', got '$Actual')" }
}

Describe 'Get-SemVer' {
    It 'extracts dotted versions from v-prefixed tags' {
        Assert-Equal (Get-SemVer 'v1.2.3') '1.2.3' 'v-prefixed version'
    }
    It 'extracts numeric core from rc/nightly tags (fix: 2.4-rc07)' {
        Assert-Equal (Get-SemVer '2.4-rc07') '2.4' 'rc version'
        Assert-Equal (Get-SemVer '2026.11.1-desktop') '2026.11.1' 'desktop tag'
    }
    It 'handles plain versions' {
        Assert-Equal (Get-SemVer '1.10.0') '1.10.0' 'plain version'
    }
}

Describe 'ConvertTo-PackageVersion' {
    It 'pads short versions to 4 parts' {
        Assert-Equal (ConvertTo-PackageVersion '6.29') '6.29.0.0' 'short version'
        Assert-Equal (ConvertTo-PackageVersion '1.27.0') '1.27.0.0' 'three-part version'
    }
    It 'keeps four-part versions and truncates longer ones' {
        Assert-Equal (ConvertTo-PackageVersion '1.2.3.4') '1.2.3.4' 'four-part version'
        Assert-Equal (ConvertTo-PackageVersion '1.2.3.4.5') '1.2.3.4' 'long version'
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
            Assert-Equal $c.DataDirectories[0].Name 'data' 'first directory name'
            Assert-Equal $c.DataDirectories[0].Target 'data' 'first directory target'
            Assert-Equal $c.DataDirectories[1].Name 'DeskflowSettings' 'second directory name'
            Assert-Equal $c.DataDirectories[1].Target 'settings' 'second directory target'
        }
        It 'normalizes string SeedDataFiles to {From,To}' {
            $c = Read-AppConfig -AppDir $tmp
            Assert-Equal $c.SeedDataFiles[0].From 'settings\a.conf' 'first seed source'
            Assert-Equal $c.SeedDataFiles[0].To 'settings\a.conf' 'first seed target'
            Assert-Equal $c.SeedDataFiles[1].From 'x' 'second seed source'
        }
        It 'rejects an invalid Category' {
            $bad = (Get-Content -LiteralPath $cfgPath -Raw) -replace '"Category": "Utilities"', '"Category": "Graphics & Media"'
            Set-Content -LiteralPath $cfgPath -Value $bad -Encoding UTF8
            $threw = $false
            try { Read-AppConfig -AppDir $tmp | Out-Null } catch { $threw = $true }
            Assert-Equal $threw $true 'invalid Category must throw'
            $good = $bad -replace '"Category": "Graphics & Media"', '"Category": "Utilities"'
            Set-Content -LiteralPath $cfgPath -Value $good -Encoding UTF8
        }
    } finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'Get-DirectoryTreeSha256' {
    It 'is stable regardless of file enumeration order' {
        $tmp = Join-Path $env:TEMP ('pap_tree_' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $tmp -Force | Out-Null
        try {
            [System.IO.File]::WriteAllText((Join-Path $tmp 'b.txt'), 'b')
            [System.IO.File]::WriteAllText((Join-Path $tmp 'a.txt'), 'a')
            $first = Get-DirectoryTreeSha256 -Path $tmp
            [System.IO.File]::WriteAllText((Join-Path $tmp 'b.txt'), 'b')  # same bytes, new timestamp
            $second = Get-DirectoryTreeSha256 -Path $tmp
            Assert-Equal $second $first 'tree hash must ignore timestamps'
            Assert-Equal $first.Length 64 'tree hash must be SHA256 hex'
        } finally {
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }
}

Describe 'Get-FileHashSHA256' {
    It 'matches a known SHA256' {
        $tmp = Join-Path $env:TEMP ('pap_hash_' + [guid]::NewGuid().ToString('N'))
        try {
            [System.IO.File]::WriteAllText($tmp, 'abc')
            # SHA256("abc") = ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad
            Assert-Equal (Get-FileHashSHA256 $tmp) 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad' 'known hash'
        } finally {
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
        }
    }
}
