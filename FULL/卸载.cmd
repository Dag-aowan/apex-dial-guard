@echo off
chcp 65001 >nul
cd /d "%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0ApexDialGuard.ps1" -Mode Uninstall
echo.
pause