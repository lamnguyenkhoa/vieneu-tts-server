@echo off
setlocal
rem One click: installs everything on the first run (uv, Python, packages, ffmpeg, .env),
rem then starts the server. Later runs only check for updates and start.
rem To start it when you log in, put a shortcut to this file (not a copy) in the
rem folder that "shell:startup" opens (Win+R, shell:startup). Set the shortcut's
rem Run option to Minimized to keep the window out of the way.
title VieNeu TTS Server
cd /d "%~dp0"

rem 1. uv (installs Python and the packages)
where uv >nul 2>nul
if not errorlevel 1 goto :have_uv
set "PATH=%USERPROFILE%\.local\bin;%PATH%"
where uv >nul 2>nul
if not errorlevel 1 goto :have_uv
echo [1/4] Installing uv...
powershell -NoProfile -ExecutionPolicy ByPass -c "irm https://astral.sh/uv/install.ps1 | iex"
where uv >nul 2>nul
if errorlevel 1 (
    echo uv could not be installed. Check the internet connection and try again.
    goto :error
)
:have_uv

rem 2. Settings: start from .env.example the first time.
if not exist ".env" if exist ".env.example" (
    echo [2/4] Creating .env from .env.example ^(edit it to change HOST, PORT, TTS_API_KEY...^)
    copy /y ".env.example" ".env" >nul
)

rem 3. Python and packages (the first run downloads several GB; later runs take seconds).
echo [3/4] Installing dependencies...
uv sync --frozen
if errorlevel 1 goto :error

rem 4. Start. imageio-ffmpeg brings an ffmpeg binary, so uploads in any format (M4A, WebM...)
rem decode without a system ffmpeg. Model weights download from Hugging Face on the first start.
rem The server reads .env itself; variables already set in the environment take precedence.
echo [4/4] Starting server (first start downloads the model)...
uv run --frozen --with imageio-ffmpeg==0.6.0 python -m app.main
if errorlevel 1 goto :error
goto :eof

:error
echo.
echo Something went wrong. See the messages above.
pause
exit /b 1
