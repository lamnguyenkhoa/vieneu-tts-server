@echo off
setlocal
rem One click: installs everything on the first run (uv, Python, packages, ffmpeg, .env),
rem then starts the server. Later runs only check for updates and start.
rem "run-vieneu-tts-server.bat setup" installs everything, then exits without starting the
rem server; start-watchdog-vieneu.bat uses it.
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
echo [1/5] Installing uv...
powershell -NoProfile -ExecutionPolicy ByPass -c "irm https://astral.sh/uv/install.ps1 | iex"
where uv >nul 2>nul
if errorlevel 1 (
    echo uv could not be installed. Check the internet connection and try again.
    goto :error
)
:have_uv

rem 2. Microsoft Visual C++ Redistributable 14.40+ (x64): onnxruntime fails to load without it
rem ("DLL initialization routine failed"). Installing it asks for administrator rights once.
powershell -NoProfile -ExecutionPolicy ByPass -Command "foreach ($k in 'HKLM:\SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\x64','HKLM:\SOFTWARE\WOW6432Node\Microsoft\VisualStudio\14.0\VC\Runtimes\x64') { $v = Get-ItemProperty $k -ErrorAction SilentlyContinue; if ($v -and $v.Installed -eq 1 -and ($v.Major -gt 14 -or ($v.Major -eq 14 -and $v.Minor -ge 40))) { exit 0 } }; exit 1"
if not errorlevel 1 goto :have_vcredist
echo [2/5] Installing the Microsoft Visual C++ Redistributable (accept the administrator prompt)...
powershell -NoProfile -ExecutionPolicy ByPass -Command "$f = Join-Path $env:TEMP 'vc_redist.x64.exe'; Invoke-WebRequest 'https://aka.ms/vs/17/release/vc_redist.x64.exe' -OutFile $f -UseBasicParsing; $p = Start-Process $f -ArgumentList '/install','/quiet','/norestart' -Verb RunAs -Wait -PassThru; if ($p.ExitCode -in 0,1638,3010) { exit 0 } else { exit $p.ExitCode }"
if errorlevel 1 (
    echo The Visual C++ Redistributable could not be installed. Install it by hand from
    echo https://aka.ms/vs/17/release/vc_redist.x64.exe and run this file again.
    goto :error
)
:have_vcredist

rem 3. Settings: start from .env.example the first time.
if not exist ".env" if exist ".env.example" (
    echo [3/5] Creating .env from .env.example ^(edit it to change HOST, PORT, TTS_API_KEY...^)
    copy /y ".env.example" ".env" >nul
)

rem 4. Python and packages (the first run downloads several GB; later runs take seconds).
echo [4/5] Installing dependencies...
uv sync --frozen
if errorlevel 1 goto :error
if /i "%~1"=="setup" exit /b 0

rem 5. Start. imageio-ffmpeg brings an ffmpeg binary, so uploads in any format (M4A, WebM...)
rem decode without a system ffmpeg. Model weights download from Hugging Face on the first start.
rem The server reads .env itself; variables already set in the environment take precedence.
echo [5/5] Starting server (first start downloads the model)...
uv run --frozen python -m app.main
if errorlevel 1 goto :error
goto :eof

:error
echo.
echo Something went wrong. See the messages above.
pause
exit /b 1
