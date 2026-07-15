@echo off
rem Verwijdert de autostart-snelkoppeling weer
powershell -NoProfile -Command ^
  "$p = [Environment]::GetFolderPath('Startup') + '\Claude Usage Overlay.lnk';" ^
  "if (Test-Path $p) { Remove-Item $p; Write-Host 'Autostart uitgeschakeld.' } else { Write-Host 'Er stond geen autostart-snelkoppeling.' }"
pause
