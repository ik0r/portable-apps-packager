# File-level regression tests for README status merging and installed-version writes.
# Plain PowerShell assertions keep these specs compatible with Pester 3 and 5.
$repoRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $repoRoot 'scripts\common.ps1')
$script:SkipMain = $true
. (Join-Path $repoRoot 'scripts\check.ps1')

function Assert-Equal {
    param($Actual, $Expected, [string]$Message)
    if ($Actual -ne $Expected) { throw "$Message (expected '$Expected', got '$Actual')" }
}

function New-StatusFixture {
    param([string]$ReadmeLineEnding = "`n")
    $root = Join-Path $env:TEMP ('pap_status_' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path (Join-Path $root 'apps\AppA') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $root 'apps\AppB') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $root 'output') -Force | Out-Null

    foreach ($pair in @(@('AppA', 'App A'), @('AppB', 'App B'))) {
        $cfg = [ordered]@{
            Id = $pair[0]; Name = $pair[1]; AppDirName = $pair[0]; MainExe = "$($pair[0]).exe"
            Category = 'Utilities'; License = [ordered]@{ Shareable = $true; OpenSource = $false; Freeware = $true; CommercialUse = $true }
            VersionSource = [ordered]@{ Type = 'Manual' }; InstalledVersion = '1.0'
        }
        Set-Content -LiteralPath (Join-Path $root "apps\$($pair[0])\config.json") -Value ($cfg | ConvertTo-Json -Depth 5) -Encoding UTF8
    }

    $lines = @(
        '# portable-apps-packager',
        '',
        '## Status (ASCII fixture)',
        '| App | Version | Package | SHA256 |',
        '|---|---:|---|---|',
        '| App A | 0.1 | `output\AppA_0.1.paf.exe` | `aaaa` |',
        '| App B | 0.2 | `output\AppB_0.2.paf.exe` | `bbbb` |',
        '',
        '## Quick start',
        ''
    )
    $readme = Join-Path $root 'README.md'
    [System.IO.File]::WriteAllText($readme, ($lines -join $ReadmeLineEnding))
    return [pscustomobject]@{
        Root = $root; Readme = $readme
        Tools = [pscustomobject]@{ Root = $root; AppsDir = (Join-Path $root 'apps'); OutputDir = (Join-Path $root 'output') }
    }
}

function New-FakePackage {
    param([object]$Fixture, [string]$AppId, [string]$Name, [string]$Version)
    $file = Join-Path $Fixture.Tools.OutputDir "${AppId}_${Version}.paf.exe"
    [System.IO.File]::WriteAllText($file, "fake-$AppId-$Version-$([guid]::NewGuid().ToString('N'))")
    $hash = Get-FileHashSHA256 $file
    $mf = [ordered]@{
        schema = 1; appId = $AppId; name = $Name; version = $Version
        packageSha256 = $hash; sourceKind = 'downloaded'; hashOrigin = 'github-digest'
    }
    [System.IO.File]::WriteAllText("$file.manifest.json", (($mf | ConvertTo-Json -Depth 5) + "`n"))
    return $file
}

Describe 'Update-ReadmeStatus' {
    It 'keeps every existing row when output is empty' {
        $fx = New-StatusFixture
        try {
            $before = [System.IO.File]::ReadAllText($fx.Readme)
            Update-ReadmeStatus -Tools $fx.Tools
            $after = [System.IO.File]::ReadAllText($fx.Readme)
            Assert-Equal $after $before 'empty output must not rewrite README'
        } finally {
            if (Test-Path -LiteralPath $fx.Root) { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }

    It 'updates only the matching row and preserves other rows' {
        $fx = New-StatusFixture
        try {
            $package = New-FakePackage -Fixture $fx -AppId 'AppA' -Name 'App A' -Version '2.0'
            $hash = Get-FileHashSHA256 $package
            Update-ReadmeStatus -Tools $fx.Tools
            $text = [System.IO.File]::ReadAllText($fx.Readme)
            if ($text -notmatch '\| App A \| 2\.0 \| `output\\AppA_2\.0\.paf\.exe` \| `' + $hash + '` \|') {
                throw "App A row was not updated: $text"
            }
            if ($text -notmatch '\| App B \| 0\.2 \| `output\\AppB_0\.2\.paf\.exe` \| `bbbb` \|') {
                throw "App B row was lost: $text"
            }
        } finally {
            if (Test-Path -LiteralPath $fx.Root) { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }

    It 'keeps only the newest artifact per appId' {
        $fx = New-StatusFixture
        try {
            New-FakePackage -Fixture $fx -AppId 'AppA' -Name 'App A' -Version '1.0' | Out-Null
            New-FakePackage -Fixture $fx -AppId 'AppA' -Name 'App A' -Version '2.0' | Out-Null
            Update-ReadmeStatus -Tools $fx.Tools
            $rows = @([System.IO.File]::ReadAllLines($fx.Readme) | Where-Object { $_ -match '^\| App A \|' })
            Assert-Equal $rows.Count 1 'must not emit duplicate App A rows'
            if ($rows[0] -notmatch '\| 2\.0 \|') { throw "newest version not selected: $($rows[0])" }
        } finally {
            if (Test-Path -LiteralPath $fx.Root) { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }

    It 'prunes missing rows only when explicitly asked' {
        $fx = New-StatusFixture
        try {
            New-FakePackage -Fixture $fx -AppId 'AppA' -Name 'App A' -Version '2.0' | Out-Null
            Update-ReadmeStatus -Tools $fx.Tools -PruneMissing
            $text = [System.IO.File]::ReadAllText($fx.Readme)
            if ($text -match 'AppB_0\.2\.paf\.exe') { throw "-PruneMissing should remove App B row: $text" }
            if ($text -notmatch 'AppA_2\.0\.paf\.exe') { throw "-PruneMissing should keep App A row: $text" }
        } finally {
            if (Test-Path -LiteralPath $fx.Root) { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }

    It 'refuses to prune when output is empty' {
        $fx = New-StatusFixture
        try {
            $before = [System.IO.File]::ReadAllText($fx.Readme)
            $threw = $false
            try { Update-ReadmeStatus -Tools $fx.Tools -PruneMissing } catch { $threw = $true }
            Assert-Equal $threw $true 'empty output with -PruneMissing must throw'
            Assert-Equal ([System.IO.File]::ReadAllText($fx.Readme)) $before 'README must remain unchanged'
        } finally {
            if (Test-Path -LiteralPath $fx.Root) { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }

    It 'preserves CRLF line endings' {
        $fx = New-StatusFixture -ReadmeLineEnding "`r`n"
        try {
            New-FakePackage -Fixture $fx -AppId 'AppA' -Name 'App A' -Version '2.0' | Out-Null
            Update-ReadmeStatus -Tools $fx.Tools
            $bytes = [System.IO.File]::ReadAllBytes($fx.Readme)
            $text = [System.Text.Encoding]::UTF8.GetString($bytes)
            $mixed = ($text -split "`r?`n").Count - 1
            $crlf = ([regex]::Matches($text, "`r`n")).Count
            Assert-Equal $crlf $mixed 'all lines must stay CRLF'
            if ($text -notmatch "`r`n$") { throw 'file must end with one newline' }
            if ($text -match "`r`n`r`n$") { throw 'file must not gain an extra trailing blank line' }
        } finally {
            if (Test-Path -LiteralPath $fx.Root) { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }
}

Describe 'Set-InstalledVersion' {
    It 'changes only the first InstalledVersion occurrence' {
        $fx = New-StatusFixture
        try {
            $apps = Join-Path $fx.Tools.AppsDir 'AppA\config.json'
            [System.IO.File]::WriteAllText($apps, '"InstalledVersion": "1.0" and again "InstalledVersion": "9.9"')
            Set-InstalledVersion -AppName 'AppA' -Version '2.0' -Tools $fx.Tools
            $text = [System.IO.File]::ReadAllText($apps)
            if ($text -notmatch '"InstalledVersion": "2\.0" and again "InstalledVersion": "9\.9"') {
                throw "unexpected replacement result: $text"
            }
        } finally {
            if (Test-Path -LiteralPath $fx.Root) { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }
}
