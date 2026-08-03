@echo off
setlocal
chcp 65001 >nul
start "" powershell.exe -NoLogo -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "%~dp0local\StarDustArchive.ps1"
endlocal
