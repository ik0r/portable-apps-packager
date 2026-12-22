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
    It 'normalizes comma-separated PE FileVersion values' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        Assert-Equal (Get-SemVer '5, 53, 0, 0') '5.53.0.0' 'PE comma version'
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

Describe 'Resolve-HashOrigin' {
    It 'maps config pin and API digests through, and TOFU to sidecar' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        Assert-Equal (Resolve-HashOrigin 'config') 'config' 'config pin keeps its origin'
        Assert-Equal (Resolve-HashOrigin 'github-digest') 'github-digest' 'API digest passes through'
        Assert-Equal (Resolve-HashOrigin 'manifest-sidecar') 'manifest-sidecar' 'manifest anchor passes through'
        Assert-Equal (Resolve-HashOrigin 'none') 'sidecar' 'no anchor becomes first-seen sidecar'
        Assert-Equal (Resolve-HashOrigin '') 'sidecar' 'empty anchor becomes sidecar'
    }
    It 'never emits the invalid none value for a config-pinned archiveCache' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        # Regression: an archiveCache with bytes.sha256 used to skip HashOrigin
        # assignment entirely, so manifest wrote hashOrigin "none".
        $origin = Resolve-HashOrigin 'config'
        Assert-Equal ($origin -ne 'none') $true 'config pin must never degrade to none'
        Assert-Equal $origin 'config' 'config pin origin is preserved'
    }
}

Describe 'Compare-Version' {
    It 'compares numeric dotted versions and tolerates rc tags' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        Assert-Equal (Compare-Version '2.52' '2.51') $true '2.52 > 2.51'
        Assert-Equal (Compare-Version '2.52' '2.52') $false 'equal is not newer'
        Assert-Equal (Compare-Version '2.52' '3.0') $false 'lower is not newer'
        Assert-Equal (Compare-Version '2.4-rc07' '2.4') $false 'rc core equals release core'
        Assert-Equal (Compare-Version '1.10.1' '1.10.0') $true 'third component'
        # Leading-zero spellings (Hash 1.04) must not be mis-parsed: 1.04 < 1.10,
        # so a published 1.10 is correctly reported as an upgrade.
        Assert-Equal (Compare-Version '1.04' '1.10') $false '1.04 is lower than 1.10'
        Assert-Equal (Compare-Version '1.10' '1.04') $true '1.10 is higher than 1.04'
    }
}

Describe 'Get-AppArchiveCachePath' {
    It 'treats files\ paths as tracked and downloads\ paths as ignored' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $tools = Get-ToolPaths
        $appDir = Join-Path $tools.AppsDir 'HashMyFiles'
        $cfg = [pscustomobject]@{
            ArchiveCachePath = 'files\hashmyfiles-{version}.zip'
            CurrentDownloadUrl = 'https://www.nirsoft.net/utils/hashmyfiles-x64.zip'
        }
        $tracked = Get-AppArchiveCachePath -Config $cfg -AppDir $appDir -Tools $tools -Version '2.52'
        Assert-Equal $tracked.Path (Join-Path $appDir 'files\hashmyfiles-2.52.zip') 'versioned tracked cache path'
        Assert-Equal $tracked.Tracked $true 'files\ cache is git-tracked'
        Assert-Equal $tracked.Versioned $true 'template is version-keyed'

        $cfg.ArchiveCachePath = 'downloads\hashmyfiles-{version}.zip'
        $ignored = Get-AppArchiveCachePath -Config $cfg -AppDir $appDir -Tools $tools -Version '2.60'
        Assert-Equal $ignored.Path (Join-Path $tools.DownloadsDir 'hashmyfiles-2.60.zip') 'versioned downloads cache path'
        Assert-Equal $ignored.Tracked $false 'downloads\ cache is gitignored'

        $cfg.ArchiveCachePath = ''
        $default = Get-AppArchiveCachePath -Config $cfg -AppDir $appDir -Tools $tools -Version '2.52'
        Assert-Equal $default.Path (Join-Path $tools.DownloadsDir 'hashmyfiles-x64.zip') 'default cache path'
        Assert-Equal $default.Tracked $false 'default cache is gitignored'
    }
}

Describe '3D projection normalization' {
    It 'derives git tracking from bytes.path and projects version.packageOverride' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $json = $baseConfig.Replace('"probe": "fixed", "installed": "1.0.0"', '"probe": "urlHtml", "VersionUrl": "https://example.com", "VersionRegex": "([0-9.]+)", "DownloadUrlTemplate": "https://example.com/fixture-{version}.zip", "installed": "1.0.0", "packageOverride": "1.0.1"')
        $json = $json.Replace('"bytes": { "source": "localDir", "path": "files" }', '"bytes": { "source": "archiveCache", "path": "files\\fixture-{version}.zip" }')
        $json = $json.Replace('"shape": { "type": "directory", "mainExe": "Fixture.exe" }', '"shape": { "type": "archive", "mainExe": "Fixture.exe" }')
        $tmpA = $null
        $tmpB = $null
        try {
            $tmpA = New-ConfigFixture -Json $json
            $cfg = Read-AppConfig -AppDir $tmpA
            Assert-Equal $cfg._dims.tracked $true 'files\\ path derives tracked=true'
            Assert-Equal $cfg.PackageVersionOverride '1.0.1' 'version.packageOverride is projected'
            Assert-Equal $cfg.VersionSource.Type 'UrlHtml' 'probe still maps correctly'

            $ignoredJson = $json.Replace('files\\fixture-{version}.zip', 'downloads\\fixture-{version}.zip')
            $tmpB = New-ConfigFixture -Json $ignoredJson
            $ignoredCfg = Read-AppConfig -AppDir $tmpB
            Assert-Equal $ignoredCfg._dims.tracked $false 'downloads\\ path derives tracked=false'
        } finally {
            Remove-TestPath $tmpA
            Remove-TestPath $tmpB
        }
    }
    It 'accepts online archiveCache without bytes.url when the probe provides a URL' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $json = $baseConfig.Replace('"probe": "fixed", "installed"', '"probe": "urlHtml", "VersionUrl": "https://example.com", "VersionRegex": "([0-9.]+)", "DownloadUrlTemplate": "https://example.com/fixture-{version}.zip", "installed"')
        $json = $json.Replace('"bytes": { "source": "localDir", "path": "files" }', '"bytes": { "source": "archiveCache", "path": "downloads\\fixture-{version}.zip" }')
        $json = $json.Replace('"shape": { "type": "directory", "mainExe": "Fixture.exe" }', '"shape": { "type": "archive", "mainExe": "Fixture.exe" }')
        $tmp = New-ConfigFixture -Json $json
        try {
            $msg = ''
            try { Read-AppConfig -AppDir $tmp } catch { $msg = $_.Exception.Message }
            Assert-Equal $msg '' 'online probe download URL replaces bytes.url'
        } finally { Remove-TestPath $tmp }
    }
    It 'still requires bytes.url when a fixed probe uses archiveCache' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $json = $baseConfig.Replace('"bytes": { "source": "localDir", "path": "files" }', '"bytes": { "source": "archiveCache", "path": "downloads\\fixture-{version}.zip" }')
        $json = $json.Replace('"shape": { "type": "directory", "mainExe": "Fixture.exe" }', '"shape": { "type": "archive", "mainExe": "Fixture.exe" }')
        $tmp = New-ConfigFixture -Json $json
        try {
            $msg = ''
            try { Read-AppConfig -AppDir $tmp } catch { $msg = $_.Exception.Message }
            Assert-Equal ($msg -match 'requires bytes.url') $true 'fixed probe must declare fallback URL'
        } finally { Remove-TestPath $tmp }
    }
}

Describe 'Resolve-VersionSource fixed probe' {
    It 'reports InstalledVersion without network for a fixed probe' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $tools = Get-ToolPaths
        $cfg = Read-AppConfig -AppDir (Join-Path $tools.AppsDir 'Bandizip6')
        Assert-Equal $cfg.VersionSource.Type 'Manual' 'fixed probe maps to Manual'
        $info = Resolve-VersionSource -Config $cfg -VersionOnly
        Assert-Equal $info.Version $cfg.InstalledVersion 'fixed check reports InstalledVersion'
        Assert-Equal $info.ExpectedShaSource 'config' 'fixed app keeps its pin as the byte anchor'
    }
}

Describe 'Remove-StaleVersionCaches' {
    It 'deletes other-version caches and sidecars but keeps the current one' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $tmp = Join-Path $env:TEMP ('pap_stale_' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $tmp -Force | Out-Null
        try {
            foreach ($n in @('hashmyfiles-2.52.zip','hashmyfiles-2.52.zip.sha256','hashmyfiles-2.60.zip','hashmyfiles-2.60.zip.sha256','other.txt')) {
                [System.IO.File]::WriteAllText((Join-Path $tmp $n), 'x')
            }
            $cache = @{ Versioned = $true; Template = 'hashmyfiles-{version}.zip'; Path = (Join-Path $tmp 'hashmyfiles-2.60.zip') }
            Remove-StaleVersionCaches -Cache $cache -KeepPath (Join-Path $tmp 'hashmyfiles-2.60.zip')
            Assert-Equal (Test-Path (Join-Path $tmp 'hashmyfiles-2.60.zip')) $true 'current cache kept'
            Assert-Equal (Test-Path (Join-Path $tmp 'hashmyfiles-2.60.zip.sha256')) $true 'current sidecar kept'
            Assert-Equal (Test-Path (Join-Path $tmp 'hashmyfiles-2.52.zip')) $false 'old cache removed'
            Assert-Equal (Test-Path (Join-Path $tmp 'hashmyfiles-2.52.zip.sha256')) $false 'old sidecar removed'
            Assert-Equal (Test-Path (Join-Path $tmp 'other.txt')) $true 'unrelated file kept'
        } finally { Remove-TestPath $tmp }
    }
}

Describe 'Remove-StaleVersionArtifacts' {
    It 'deletes older-version manifest + installer of the same app, keeps current' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $tmp = Join-Path $env:TEMP ('pap_prune_' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $tmp -Force | Out-Null
        try {
            $fx = [pscustomobject]@{ Tools = [pscustomobject]@{ OutputDir = $tmp } }
            New-FakePackage -Fixture $fx -AppId 'BitwardenPortable' -Name 'Bitwarden' -Version '2026.11.2' | Out-Null
            New-FakePackage -Fixture $fx -AppId 'BitwardenPortable' -Name 'Bitwarden' -Version '2026.11.1' | Out-Null

            $removed = @(Remove-StaleVersionArtifacts -OutputDir $tmp -AppId 'BitwardenPortable' -KeepVersion '2026.11.2')

            Assert-Equal (Test-Path (Join-Path $tmp 'BitwardenPortable_2026.11.2.paf.exe')) $true 'current installer kept'
            Assert-Equal (Test-Path (Join-Path $tmp 'BitwardenPortable_2026.11.2.paf.exe.manifest.json')) $true 'current manifest kept'
            Assert-Equal (Test-Path (Join-Path $tmp 'BitwardenPortable_2026.11.1.paf.exe')) $false 'older installer removed'
            Assert-Equal (Test-Path (Join-Path $tmp 'BitwardenPortable_2026.11.1.paf.exe.manifest.json')) $false 'older manifest removed'
            Assert-Equal ($removed.Count -ge 2) $true 'reports both removed files'
        } finally { Remove-TestPath $tmp }
    }
    It 'leaves other apps and newer versions untouched' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $tmp = Join-Path $env:TEMP ('pap_prune_' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $tmp -Force | Out-Null
        try {
            $fx = [pscustomobject]@{ Tools = [pscustomobject]@{ OutputDir = $tmp } }
            New-FakePackage -Fixture $fx -AppId 'TermarkPortable' -Name 'Termark' -Version '1.10.0' | Out-Null
            New-FakePackage -Fixture $fx -AppId 'TermarkPortable' -Name 'Termark' -Version '1.10.1' | Out-Null
            New-FakePackage -Fixture $fx -AppId 'OtherPortable' -Name 'Other' -Version '1.0.0' | Out-Null

            # Rebuilding an OLD version must not delete a newer one, nor other apps.
            Remove-StaleVersionArtifacts -OutputDir $tmp -AppId 'TermarkPortable' -KeepVersion '1.10.0' | Out-Null

            Assert-Equal (Test-Path (Join-Path $tmp 'TermarkPortable_1.10.1.paf.exe.manifest.json')) $true 'newer manifest kept on old rebuild'
            Assert-Equal (Test-Path (Join-Path $tmp 'TermarkPortable_1.10.0.paf.exe.manifest.json')) $true 'rebuilt version kept'
            Assert-Equal (Test-Path (Join-Path $tmp 'OtherPortable_1.0.0.paf.exe.manifest.json')) $true 'other app untouched'
        } finally { Remove-TestPath $tmp }
    }
    It 'skips unreadable manifests instead of deleting them' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $tmp = Join-Path $env:TEMP ('pap_prune_' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $tmp -Force | Out-Null
        try {
            [System.IO.File]::WriteAllText((Join-Path $tmp 'BitwardenPortable_2026.11.1.paf.exe.manifest.json'), '{ not json')
            [System.IO.File]::WriteAllText((Join-Path $tmp 'BitwardenPortable_2026.11.1.paf.exe'), 'x')

            Remove-StaleVersionArtifacts -OutputDir $tmp -AppId 'BitwardenPortable' -KeepVersion '2026.11.2' | Out-Null

            Assert-Equal (Test-Path (Join-Path $tmp 'BitwardenPortable_2026.11.1.paf.exe.manifest.json')) $true 'corrupt manifest left for inspection'
            Assert-Equal (Test-Path (Join-Path $tmp 'BitwardenPortable_2026.11.1.paf.exe')) $true 'its installer left too'
        } finally { Remove-TestPath $tmp }
    }
    It 'is invoked by both build and finalize so upgrades cannot leave stale git manifests' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $root = Split-Path $PSScriptRoot -Parent
        $build = [System.IO.File]::ReadAllText((Join-Path $root 'scripts/build.ps1'))
        $finalize = [System.IO.File]::ReadAllText((Join-Path $root 'scripts/finalize.ps1'))
        Assert-Equal ($build -match 'Remove-StaleVersionArtifacts') $true 'build.ps1 prunes on the runner'
        Assert-Equal ($finalize -match 'Remove-StaleVersionArtifacts') $true 'finalize.ps1 prunes the checkout that gets committed'
    }
}

Describe 'Set-ConfigJsonProperty' {
    It 'MarkInstalled updates version.installed in a 3D config' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $tmp = $null
        try {
            $tmp = New-ConfigFixture -Json $baseConfig
            $appDir = Split-Path $tmp -Parent
            $fixtureRoot = Join-Path $env:TEMP ('pap_mark_' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path (Join-Path $fixtureRoot 'apps\FixturePortable') -Force | Out-Null
            Copy-Item -LiteralPath (Join-Path $tmp 'config.json') -Destination (Join-Path $fixtureRoot 'apps\FixturePortable\config.json') -Force
            $tools = [pscustomobject]@{ AppsDir = (Join-Path $fixtureRoot 'apps') }
            Set-InstalledVersion -AppName 'FixturePortable' -Version '2.0' -Tools $tools
            $c = Read-AppConfig -AppDir (Join-Path $fixtureRoot 'apps\FixturePortable')
            Assert-Equal $c.version.installed '2.0' '3D version.installed updated'
        } finally { Remove-TestPath $tmp; Remove-TestPath $fixtureRoot }
    }
    It 'changes only the target property line, not a note mentioning it' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $tmp = Join-Path $env:TEMP ('pap_prop_' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $tmp -Force | Out-Null
        try {
            $cfg = Join-Path $tmp 'config.json'
            $json = @'
{
  "_notes": "old InstalledVersion was \"9.9\" in a note",
  "InstalledVersion": "1.0"
}
'@
            [System.IO.File]::WriteAllText($cfg, $json)
            Set-ConfigJsonProperty -Path $cfg -Property 'InstalledVersion' -Value '2.0'
            $text = [System.IO.File]::ReadAllText($cfg)
            if ($text -notmatch '(?m)^\s*"InstalledVersion": "2\.0"$') { throw "property not updated: $text" }
            if ($text -notmatch '9\.9') { throw "note text was modified: $text" }
        } finally { Remove-TestPath $tmp }
    }
}

Describe 'Read-AppConfig normalization' {
    It 'normalizes shorthand DataDirectories to {Name, Target}' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $tmp = $null
        try {
            $json = $baseConfig.Replace('"shape":', '"DataDirectories": ["data"], "shape":')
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
            $json = $baseConfig.Replace('"shape":', '"SeedDataFiles": ["settings\\Deskflow.conf"], "shape":')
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
    It 'rejects bytes.source/shape.type combinations that the engine cannot honor' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $tmp = $null
        try {
            # localDir is copied as a directory; an "archive" shape would be a
            # silent no-op because unpacking is driven by bytes.source.
            $json = $baseConfig.Replace('"shape": { "type": "directory"', '"shape": { "type": "archive"')
            $tmp = New-ConfigFixture -Json $json
            $msg = ''
            try { Read-AppConfig -AppDir $tmp } catch { $msg = $_.Exception.Message }
            Assert-Equal ($msg -match 'incompatible with shape.type') $true 'localDir + archive must be rejected'
        } finally { Remove-TestPath $tmp }
    }
    It 'accepts the valid localDir + directory and archiveCache + archive pairs' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $tmpA = $null; $tmpB = $null
        try {
            $tmpA = New-ConfigFixture -Json $baseConfig
            try { Read-AppConfig -AppDir $tmpA } catch { throw "localDir + directory should be valid: $_" }
            $json = $baseConfig.Replace('"source": "localDir", "path": "files"', '"source": "archiveCache", "path": "files\\fixture-{version}.zip", "url": "https://example.com/fixture.zip"')
            $json = $json.Replace('"type": "directory"', '"type": "archive"')
            $tmpB = New-ConfigFixture -Json $json
            try { Read-AppConfig -AppDir $tmpB } catch { throw "archiveCache + archive should be valid: $_" }
            Assert-Equal $true $true 'both valid pairs accepted'
        } finally { Remove-TestPath $tmpA; Remove-TestPath $tmpB }
    }
    It 'rejects localArchive + singleFile (engine always unpacks a tracked ZIP)' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $tmp = $null
        try {
            $json = $baseConfig.Replace('"source": "localDir", "path": "files"', '"source": "localArchive", "path": "files\\fixture.zip"')
            $json = $json.Replace('"type": "directory"', '"type": "singleFile"')
            $tmp = New-ConfigFixture -Json $json
            $msg = ''
            try { Read-AppConfig -AppDir $tmp } catch { $msg = $_.Exception.Message }
            Assert-Equal ($msg -match 'incompatible with shape.type') $true 'localArchive + singleFile must be rejected'
        } finally { Remove-TestPath $tmp }
    }
    It 'accepts localArchive + archive' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $tmp = $null
        try {
            $json = $baseConfig.Replace('"source": "localDir", "path": "files"', '"source": "localArchive", "path": "files\\fixture.zip"')
            $json = $json.Replace('"type": "directory"', '"type": "archive"')
            $tmp = New-ConfigFixture -Json $json
            try { Read-AppConfig -AppDir $tmp } catch { throw "localArchive + archive should be valid: $_" }
            Assert-Equal $true $true 'localArchive + archive accepted'
        } finally { Remove-TestPath $tmp }
    }
}

Describe 'Assert-AppConfig field validation' {
    It 'rejects a malformed bytes.sha256 before any download' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $tmp = $null
        try {
            $json = $baseConfig.Replace('"source": "localDir", "path": "files"', '"source": "localDir", "path": "files", "sha256": "abc123"')
            $tmp = New-ConfigFixture -Json $json
            $threw = $false
            try { Read-AppConfig -AppDir $tmp } catch { $threw = $true }
            Assert-Equal $threw $true 'malformed bytes.sha256 must throw'
        } finally { Remove-TestPath $tmp }
    }
    It 'rejects a well-formed bytes.sha256 on localDir (tree hash is the anchor)' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $tmp = $null
        try {
            $pin = 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad'
            $json = $baseConfig.Replace('"source": "localDir", "path": "files"', ('"source": "localDir", "path": "files", "sha256": "' + $pin + '"'))
            $tmp = New-ConfigFixture -Json $json
            $msg = ''
            try { Read-AppConfig -AppDir $tmp } catch { $msg = $_.Exception.Message }
            Assert-Equal ($msg -match 'not supported for localDir') $true 'localDir must not carry a single-file pin'
        } finally { Remove-TestPath $tmp }
    }
    It 'requires VersionUrl and VersionRegex for urlHtml/urlYaml probes' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $tmp = $null
        try {
            $json = $baseConfig.Replace('"probe": "fixed", "installed"', '"probe": "urlHtml", "installed"')
            $tmp = New-ConfigFixture -Json $json
            $threw = $false
            try { Read-AppConfig -AppDir $tmp } catch { $threw = $true }
            Assert-Equal $threw $true 'missing VersionUrl/VersionRegex must throw'
        } finally { Remove-TestPath $tmp }
    }
    It 'rejects a version object without probe' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $tmp = $null
        try {
            $json = $baseConfig.Replace('"probe": "fixed", "installed": "1.0.0"', '"installed": "1.0.0"')
            $tmp = New-ConfigFixture -Json $json
            $msg = ''
            try { Read-AppConfig -AppDir $tmp } catch { $msg = $_.Exception.Message }
            Assert-Equal ($msg -match 'version\.probe is required') $true 'missing probe must be rejected at config load'
        } finally { Remove-TestPath $tmp }
    }
    It 'requires a urlHtml download URL pattern' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $tmp = $null
        try {
            $json = $baseConfig.Replace('"probe": "fixed", "installed"', '"probe": "urlHtml", "VersionUrl": "https://example.com", "VersionRegex": "([0-9.]+)", "installed"')
            $tmp = New-ConfigFixture -Json $json
            $msg = ''
            try { Read-AppConfig -AppDir $tmp } catch { $msg = $_.Exception.Message }
            Assert-Equal ($msg -match 'DownloadUrlRegex or DownloadUrlTemplate') $true 'missing urlHtml download pattern must be rejected at config load'
        } finally { Remove-TestPath $tmp }
    }
    It 'requires a urlYaml download URL template' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $tmp = $null
        try {
            $json = $baseConfig.Replace('"probe": "fixed", "installed"', '"probe": "urlYaml", "VersionUrl": "https://example.com", "VersionRegex": "([0-9.]+)", "installed"')
            $tmp = New-ConfigFixture -Json $json
            $msg = ''
            try { Read-AppConfig -AppDir $tmp } catch { $msg = $_.Exception.Message }
            Assert-Equal ($msg -match 'DownloadUrlTemplate') $true 'missing urlYaml template must be rejected at config load'
        } finally { Remove-TestPath $tmp }
    }
    It 'rejects {version} in a parent directory segment of archiveCache path' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $tmp = $null
        try {
            $json = $baseConfig.Replace('"source": "localDir", "path": "files"', '"source": "archiveCache", "path": "files\\{version}\\fixture.zip"')
            $json = $json.Replace('"type": "directory"', '"type": "archive"')
            $tmp = New-ConfigFixture -Json $json
            $msg = ''
            try { Read-AppConfig -AppDir $tmp } catch { $msg = $_.Exception.Message }
            Assert-Equal ($msg -match 'filename segment') $true 'directory-segment {version} must be rejected'
        } finally { Remove-TestPath $tmp }
    }
}

Describe 'Get-DownloadMismatchMessage' {
    It 'keeps config, tool, bundled and sidecar recovery steps distinct' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $dest = 'C:\cache\app.zip'
        $side = "$dest.sha256"
        $config = Get-DownloadMismatchMessage -Source 'config' -Destination $dest -SidecarPath $side
        Assert-Equal ($config -match 'config\.json ExpectedSha256 pin') $true 'config anchor'
        Assert-Equal ($config -match 'Deleting the cache or sidecar will NOT change') $true 'config recovery'

        $tool = Get-DownloadMismatchMessage -Source 'tool-pin' -Destination $dest -SidecarPath $side
        Assert-Equal ($tool -match 'hard-coded official tool SHA256') $true 'tool anchor'
        Assert-Equal ($tool -match 'do NOT delete the cache') $true 'tool recovery'

        $bundled = Get-DownloadMismatchMessage -Source 'bundled-pin' -Destination $dest -SidecarPath $side
        Assert-Equal ($bundled -match 'BundledFiles fixed SHA256 pin') $true 'bundled anchor'
        Assert-Equal ($bundled -match 'deleting the cache will NOT bypass') $true 'bundled recovery'

        $sidecar = Get-DownloadMismatchMessage -Source 'sidecar' -Destination $dest -SidecarPath $side
        Assert-Equal ($sidecar -match 'recorded SHA256 sidecar') $true 'sidecar anchor'
        Assert-Equal ($sidecar -match 'remove BOTH') $true 'sidecar recovery'
    }
    It 'reports manifest-sidecar instead of pretending the hash is a config pin' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $mf = 'C:\output\App_1.0.paf.exe.manifest.json'
        $msg = Get-DownloadMismatchMessage -Source 'manifest-sidecar' -Destination 'C:\cache\app.zip' -SidecarPath 'C:\cache\app.zip.sha256' -ManifestPath $mf
        Assert-Equal ($msg -match 'build manifest') $true 'manifest anchor'
        Assert-Equal ($msg -match 'normal build without -NoUpdateCheck') $true 'prefer normal build to re-resolve URL/digest'
        Assert-Equal ($msg -match 'explicit ExpectedSha256 in config\.json') $true 'explicit pin alternative'
        Assert-Equal ($msg -match "manifest's upstreamUrl") $true 'offline rebuild must verify the URL recorded in the manifest'
        Assert-Equal ($msg -match 'delete the manifest') $true 'offline rebuild must remove the old manifest'
        Assert-Equal ($msg -match "cache \('C:\\cache\\app\.zip'\)") $true 'cache must be removed'
        Assert-Equal ($msg -match 'config\.json ExpectedSha256 pin') $false 'must not claim a config pin'
    }
    It 'does not tell users to delete cache for a GitHub digest mismatch' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $msg = Get-DownloadMismatchMessage -Source 'github-digest' -Destination 'C:\cache\app.zip' -SidecarPath 'C:\cache\app.zip.sha256'
        Assert-Equal ($msg -match 'GitHub release asset digest') $true 'digest anchor'
        Assert-Equal ($msg -match 'deleting cache') $false 'stale cache is already removed before this error'
        Assert-Equal ($msg -match 'do not bypass the digest check') $true 'keep digest verification'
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

Describe 'Assert-ArchiveSha256Pin' {
    It 'returns the actual hash and accepts a correct pin' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $tmp = $null
        try {
            $tmp = Join-Path $env:TEMP ('pap_pin_' + [guid]::NewGuid().ToString('N'))
            [System.IO.File]::WriteAllText($tmp, 'abc')
            $hash = 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad'
            Assert-Equal (Assert-ArchiveSha256Pin -Archive $tmp -ExpectedSha256 $hash) $hash 'correct pin returns hash'
            Assert-Equal (Assert-ArchiveSha256Pin -Archive $tmp -ExpectedSha256 '') $hash 'empty pin still returns hash'
        } finally { Remove-TestPath $tmp }
    }
    It 'throws when one byte of the pinned archive is changed' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $tmp = $null
        try {
            $tmp = Join-Path $env:TEMP ('pap_pin_' + [guid]::NewGuid().ToString('N'))
            [System.IO.File]::WriteAllText($tmp, 'abc')
            $hash = 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad'
            [System.IO.File]::WriteAllText($tmp, 'abd')
            $threw = $false
            try { Assert-ArchiveSha256Pin -Archive $tmp -ExpectedSha256 $hash -Label 'LocalSourceArchive' } catch { $threw = $true }
            Assert-Equal $threw $true 'a one-byte change must throw'
        } finally { Remove-TestPath $tmp }
    }
}
