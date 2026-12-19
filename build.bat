@echo off
chcp 65001 >nul
REM Convenience launcher for portable-apps-packager. Usage:
REM   build.bat check
REM   build.bat check -RefreshHashes
REM   build.bat check hashmyfiles                  (urlHtml: online version from official page, read-only)
REM   build.bat netcatty
REM   build.bat netcatty -InstalledSource "D:\path with spaces\app" -Force
REM   build.bat all
REM All arguments are relayed verbatim to scripts\cli.ps1 via -File, which lets
REM PowerShell parse quoting itself so paths with spaces stay intact.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\cli.ps1" %*
