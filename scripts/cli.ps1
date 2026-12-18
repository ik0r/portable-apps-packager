# Relay entry point used by build.bat.
# Under `powershell.exe -File`, PowerShell itself parses the argument list, so
# quoted arguments containing spaces are preserved as single tokens (unlike
# -Command, where cmd.exe concatenates %* into the command string).
$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath (Split-Path -Parent $PSScriptRoot)

$a = @($args)
if ($a.Count -eq 0) {
    Write-Host 'Usage: build.bat check [-RefreshHashes] | <app> [options] | all [options]'
    exit 0
}
$cmd = [string]$a[0]
# Force an array even for a single option: PowerShell otherwise unrolls a
# one-element array to a string and splatting then passes individual chars.
$rest = @()
if ($a.Count -gt 1) { $rest = @($a[1..($a.Count - 1)]) }

# Clear any stale native exit code before invoking the child script; the relay
# must not report an old failure from a command run earlier in this process.
$global:LASTEXITCODE = 0
if ($cmd -eq 'check') {
    & '.\scripts\check.ps1' @rest
} else {
    & '.\scripts\build.ps1' -App $cmd @rest
}
$code = $LASTEXITCODE
if ($null -eq $code) { $code = 0 }
exit $code
