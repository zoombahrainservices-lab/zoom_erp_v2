Option Explicit

Dim shell, folder, script
Set shell = CreateObject("Wscript.Shell")
folder = CreateObject("Scripting.FileSystemObject").GetParentFolderName(WScript.ScriptFullName)
script = folder & "\Start-ZoomAccounting.ps1"

shell.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -Command ""Unblock-File -LiteralPath '" & script & "'""", 0, True
shell.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -Sta -File """ & script & """", 0, False
