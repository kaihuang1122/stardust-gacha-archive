@echo off
setlocal
powershell.exe -NoLogo -NoProfile -WindowStyle Hidden -Command "try { Invoke-WebRequest -UseBasicParsing -Uri 'http://127.0.0.1:27183/api/shutdown' -Method Post -Headers @{ Origin = 'http://127.0.0.1:27183' } | Out-Null } catch { }"
endlocal
