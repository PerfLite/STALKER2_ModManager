@echo off
rem S.T.A.L.K.E.R. 2 Mod Manager - launch with console (use if the window does not open)
powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File "%~dp0STALKER2ModManager.ps1" -ShowConsole
echo.
echo Exit code: %errorlevel%
pause
