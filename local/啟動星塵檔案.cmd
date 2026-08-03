@echo off
setlocal
chcp 65001 >nul
title 星塵檔案 - 本機抽卡紀錄
cd /d "%~dp0.."
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0StarDustArchive.ps1"
if errorlevel 1 (
  echo.
  echo 星塵檔案未能啟動。請查看上方訊息，修正後再試。
  pause
)
endlocal
