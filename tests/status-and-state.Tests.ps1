# File-level regression tests for README status merging and installed-version writes.
# Plain PowerShell assertions keep these specs compatible with Pester 3 and 5.
# Helpers are dot-sourced INSIDE each It: Pester 5 gives every It a fresh scope.
Describe 'Update-ReadmeStatus' {
    It 'keeps every existing row when output is empty' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $fx = New-StatusFixture
        try {
            $before = [System.IO.File]::ReadAllText($fx.Readme)
            Update-ReadmeStatus -Tools $fx.Tools
            $after = [System.IO.File]::ReadAllText($fx.Readme)
            Assert-Equal $after $before 'empty output must not rewrite README'
        } finally { Remove-TestPath $fx.Root }
    }

    It 'updates only the matching row and preserves other rows' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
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
        } finally { Remove-TestPath $fx.Root }
    }

    It 'keeps only the newest artifact per appId' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $fx = New-StatusFixture
        try {
            New-FakePackage -Fixture $fx -AppId 'AppA' -Name 'App A' -Version '1.0' | Out-Null
            New-FakePackage -Fixture $fx -AppId 'AppA' -Name 'App A' -Version '2.0' | Out-Null
            Update-ReadmeStatus -Tools $fx.Tools
            $rows = @([System.IO.File]::ReadAllLines($fx.Readme) | Where-Object { $_ -match '^\| App A \|' })
            Assert-Equal $rows.Count 1 'must not emit duplicate App A rows'
            if ($rows[0] -notmatch '\| 2\.0 \|') { throw "newest version not selected: $($rows[0])" }
        } finally { Remove-TestPath $fx.Root }
    }

    It 'prunes missing rows only when explicitly asked' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $fx = New-StatusFixture
        try {
            New-FakePackage -Fixture $fx -AppId 'AppA' -Name 'App A' -Version '2.0' | Out-Null
            Update-ReadmeStatus -Tools $fx.Tools -PruneMissing
            $text = [System.IO.File]::ReadAllText($fx.Readme)
            if ($text -match 'AppB_0\.2\.paf\.exe') { throw "-PruneMissing should remove App B row: $text" }
            if ($text -notmatch 'AppA_2\.0\.paf\.exe') { throw "-PruneMissing should keep App A row: $text" }
        } finally { Remove-TestPath $fx.Root }
    }

    It 'refuses to prune when output is empty' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $fx = New-StatusFixture
        try {
            $before = [System.IO.File]::ReadAllText($fx.Readme)
            $threw = $false
            try { Update-ReadmeStatus -Tools $fx.Tools -PruneMissing } catch { $threw = $true }
            Assert-Equal $threw $true 'empty output with -PruneMissing must throw'
            Assert-Equal ([System.IO.File]::ReadAllText($fx.Readme)) $before 'README must remain unchanged'
        } finally { Remove-TestPath $fx.Root }
    }

    It 'preserves CRLF line endings' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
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
        } finally { Remove-TestPath $fx.Root }
    }
}

Describe 'Set-InstalledVersion' {
    It 'changes only the JSON property line, not a note mentioning the field' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $fx = New-StatusFixture
        try {
            $apps = Join-Path $fx.Tools.AppsDir 'AppA\config.json'
            $json = @'
{
  "_notes": "example: \"InstalledVersion\": \"9.9\" in a comment",
  "InstalledVersion": "1.0"
}
'@
            [System.IO.File]::WriteAllText($apps, $json)
            Set-InstalledVersion -AppName 'AppA' -Version '2.0' -Tools $fx.Tools
            $text = [System.IO.File]::ReadAllText($apps)
            if (-not $text.Contains('_notes') -or -not $text.Contains('9.9')) {
                throw "note text was modified: $text"
            }
            if ($text -notmatch '(?m)^\s*"InstalledVersion": "2\.0"$') {
                throw "top-level field was not updated: $text"
            }
        } finally { Remove-TestPath $fx.Root }
    }
}
