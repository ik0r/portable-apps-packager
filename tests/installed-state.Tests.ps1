# File-level regression tests for installed-version writes.
# Plain PowerShell assertions keep these specs compatible with Pester 3 and 5.
# Helpers are dot-sourced INSIDE each It: Pester 5 gives every It a fresh scope.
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
