@echo off
chcp 65001 >nul
REM Convenience launcher for portable-apps-packager. Usage:
REM   build.bat check
REM   build.bat check -RefreshHashes
REM   build.bat netcatty
REM   build.bat netcatty -InstalledSource D:\path\to\app -NoUpdateCheck -Force
REM   build.bat all
REM All arguments after the command word are forwarded verbatim to the script.

powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "& { Set-Location '%~dp0'; if ('%~1' -eq 'check') { & '.\scripts\check.ps1' %2 %3 %4 %5 %6 %7 %8 %9 } elseif ('%~1' -ne '') { & '.\scripts\build.ps1' -App '%~1' %2 %3 %4 %5 %6 %7 %8 %9 } else { Write-Host 'Usage: build.bat check [-RefreshHashes] | <app> [options] | all' } }"
