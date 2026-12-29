@echo off
rem Starts the TTS server in the background and restarts it whenever it stops.
rem This window then stays open showing watchdog.log. It is only a viewer: closing it
rem leaves the watchdog and the server running.
rem The first run installs everything, in this window.
rem Safe to run twice: the second watchdog exits. Stop with stop-watchdog-vieneu.bat.
rem Don't also run run-vieneu-tts-server.bat: both would use the same port.

setlocal
set "VIENEU_DIR=%~dp0"

rem The offline bundle has its own Python and models, so it has nothing to set up.
if not exist "%~dp0python\python.exe" (
    call "%~dp0run-vieneu-tts-server.bat" setup
    if errorlevel 1 exit /b 1
)

start "VieNeu TTS watchdog" /min powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0watchdog-vieneu.ps1"

echo.
echo The watchdog is running the server in the background. Closing this window does not stop it.
echo The first start downloads the model, which can take several minutes.
echo To stop: stop-watchdog-vieneu.bat. Server output: server.log. Watchdog status:
echo.
title VieNeu TTS watchdog status
rem Give the watchdog a moment to create its log on a first run.
powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "$log = Join-Path $env:VIENEU_DIR 'watchdog.log'; while (-not (Test-Path -LiteralPath $log)) { Start-Sleep -Milliseconds 500 }; Get-Content -LiteralPath $log -Tail 10 -Wait -Encoding UTF8"
exit /b 0
