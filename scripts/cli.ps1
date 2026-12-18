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
$rest = if ($a.Count -gt 1) { $a[1..($a.Count - 1)] } else { @() }

if ($cmd -eq 'check') {
    & '.\scripts\check.ps1' @rest
} else {
    & '.\scripts\build.ps1' -App $cmd @rest
}
exit $LASTEXITCODE
