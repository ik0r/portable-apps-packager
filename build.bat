@echo off
chcp 65001 >nul
REM Convenience launcher for portable-apps-packager. Usage:
REM   build.bat check
REM   build.bat netcatty
REM   build.bat netcatty -InstalledSource D:\path\to\app -NoUpdateCheck -Force
REM   build.bat all

powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "& { Set-Location '%~dp0'; if ('%~1' -eq 'check') { & '.\scripts\check.ps1' } elseif ('%~1' -ne '') { & '.\scripts\build.ps1' -App '%~1' %2 %3 %4 %5 } else { Write-Host 'Usage: build.bat check | <app> [options] | all' } }"
