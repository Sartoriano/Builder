@echo off
setlocal

where pwsh >nul 2>nul
if errorlevel 1 (
    echo PowerShell 7 pwsh was not found. Install PowerShell 7 and try again.
    exit /b 127
)

pwsh -NoProfile -File "%~dp0run.ps1" %*
exit /b %ERRORLEVEL%
