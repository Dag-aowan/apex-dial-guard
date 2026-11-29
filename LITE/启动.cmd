@echo off
chcp 65001 >nul
cd /d "%~dp0"
start "" powershell -NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0ApexDialLite.ps1" -Mode GUI