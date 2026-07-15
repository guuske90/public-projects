@echo off
rem Zet een snelkoppeling in de opstartmap zodat de overlay meestart met Windows
powershell -NoProfile -Command ^
  "$ws = New-Object -ComObject WScript.Shell;" ^
  "$lnk = $ws.CreateShortcut([Environment]::GetFolderPath('Startup') + '\Claude Usage Overlay.lnk');" ^
  "$lnk.TargetPath = 'wscript.exe';" ^
  "$lnk.Arguments = '\"%~dp0Start Claude Usage Overlay.vbs\"';" ^
  "$lnk.WorkingDirectory = '%~dp0';" ^
  "$lnk.Save();" ^
  "Write-Host 'Autostart ingeschakeld.'"
pause
