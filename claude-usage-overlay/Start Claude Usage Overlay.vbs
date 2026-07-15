' Start de Claude Usage Overlay zonder zichtbaar consolevenster
Set fso = CreateObject("Scripting.FileSystemObject")
appDir = fso.GetParentFolderName(WScript.ScriptFullName)
cmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & appDir & "\ClaudeUsageOverlay.ps1"""
CreateObject("Wscript.Shell").Run cmd, 0, False
