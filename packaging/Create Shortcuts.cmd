@echo off
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Create Shortcuts.ps1"
if not %ERRORLEVEL%==0 pause
