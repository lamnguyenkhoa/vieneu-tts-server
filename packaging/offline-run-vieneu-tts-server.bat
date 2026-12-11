@echo off
setlocal
rem Offline bundle: starts the server with the bundled Python and models. Nothing is downloaded.
rem To start it when you log in, put a shortcut to this file (not a copy) in the
rem folder that "shell:startup" opens (Win+R, shell:startup).
title VieNeu TTS Server
cd /d "%~dp0"

set "PY=%~dp0python\python.exe"
if not exist "%PY%" (
    echo Bundled Python not found: %PY%
    pause
    exit /b 1
)

rem Models come from hf-cache\ next to this file; never try the network.
if not defined HF_HOME set "HF_HOME=%~dp0hf-cache"
if not defined HF_HUB_OFFLINE set "HF_HUB_OFFLINE=1"
if not defined TRANSFORMERS_OFFLINE set "TRANSFORMERS_OFFLINE=1"
set "HF_HUB_DISABLE_TELEMETRY=1"

rem Settings (HOST, PORT, TTS_API_KEY, ...) come from .env if present; see .env.example.
rem The server reads .env itself; variables already set in the environment take precedence.
echo Starting server...
"%PY%" -m app.main
if errorlevel 1 goto :error
goto :eof

:error
echo.
echo Something went wrong. See the messages above.
pause
exit /b 1
