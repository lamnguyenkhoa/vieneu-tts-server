@echo off
rem Stops the watchdog and the TTS server it runs.

powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "%~dp0watchdog-vieneu.ps1" -Stop
set "EXIT_CODE=%errorlevel%"
timeout /t 5 >nul 2>nul
exit /b %EXIT_CODE%
