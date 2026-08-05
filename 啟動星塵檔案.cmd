@echo off
setlocal
chcp 65001 >nul
if exist "%~dp0星塵檔案.exe" (
  start "" "%~dp0星塵檔案.exe"
  exit /b 0
)
start "" powershell.exe -NoLogo -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "%~dp0local\StarDustArchive.ps1"
endlocal
