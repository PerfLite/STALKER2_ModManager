@echo off
rem S.T.A.L.K.E.R. 2 Mod Manager - launch without console window
rem conhost.exe forces the classic console so -WindowStyle Hidden works even with Windows Terminal
if exist "%SystemRoot%\System32\conhost.exe" (
  start "" "%SystemRoot%\System32\conhost.exe" powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "%~dp0STALKER2ModManager.ps1"
) else (
  start "" powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "%~dp0STALKER2ModManager.ps1"
)
