# Builds a self-contained copy of the server for a Windows x64 machine without internet.
#
# Run on a Windows x64 machine WITH internet, from the project folder:
#   powershell -ExecutionPolicy ByPass -File packaging\make-offline-bundle.ps1 [-IncludeData] [-NoZip]
#
#   -IncludeData  also copy data\ (cloned voices, LoRA sessions and trained LoRA voices)
#   -NoZip        leave the folder only; skip the (slow, several GB) zip
#
# Output: dist\vieneu-tts-server-offline\ and dist\vieneu-tts-server-offline.zip. The
# bundle holds a portable Python with every package from uv.lock installed into it (CUDA
# 12.8 PyTorch included), the Hugging Face models in hf-cache\, and app\. The target needs
# neither uv nor Python nor internet. For the GPU it needs an NVIDIA driver new enough for
# CUDA 12.8; without one the server runs on the CPU (ONNX).

param([switch]$IncludeData, [switch]$NoZip)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
Set-Location $root

$name = "vieneu-tts-server-offline"
$dist = Join-Path $root "dist"
$out = Join-Path $dist $name
$zip = Join-Path $dist "$name.zip"
# Models are downloaded here once and reused by later builds.
$hfStaging = Join-Path $dist "hf-staging"

# Hugging Face repos the server loads: the v3 Turbo model (GPU: update\, CPU: onnx*\ and
# the speaker encoder/denoiser for cloning), the MOSS codec (GPU) and its ONNX build (CPU).
$repos = @("pnnbao-ump/VieNeu-TTS-v3-Turbo", "OpenMOSS-Team/MOSS-Audio-Tokenizer-Nano",
           "OpenMOSS-Team/MOSS-Audio-Tokenizer-Nano-ONNX")
$cudaIndex = "https://download.pytorch.org/whl/cu128"

function Invoke-Checked {
    param([string]$exe, [string[]]$argv)
    & $exe @argv
    if ($LASTEXITCODE -ne 0) { throw "$exe $($argv -join ' ') failed (exit code $LASTEXITCODE)" }
}

function Copy-Tree {
    param([string]$from, [string]$to, [string[]]$excludeDirs = @())
    # robocopy copies what symlinks point to (the HF cache uses them), and exit codes
    # below 8 mean success.
    $xd = @("__pycache__") + $excludeDirs
    robocopy $from $to /E /NFL /NDL /NJH /NJS /NP /XD @xd | Out-Null
    if ($LASTEXITCODE -ge 8) { throw "robocopy $from -> $to failed (exit code $LASTEXITCODE)" }
}

if (-not (Get-Command uv -ErrorAction SilentlyContinue)) { throw "uv is not on PATH" }

# 1. Make sure .venv matches uv.lock; its base Python is the one we bundle.
Invoke-Checked uv @("sync", "--frozen")
$pyHome = (& ".venv\Scripts\python.exe" -c "import sys; print(sys.base_prefix)").Trim()
if (-not (Test-Path (Join-Path $pyHome "python.exe"))) { throw "No python.exe in $pyHome" }
Write-Host "Python: $pyHome"

# 2. Start clean.
if (Test-Path $out) { Remove-Item -Recurse -Force $out }
if (Test-Path $zip) { Remove-Item -Force $zip }
New-Item -ItemType Directory -Force $out | Out-Null

# 3. Copy the portable Python and install the locked packages into it.
$py = Join-Path $out "python\python.exe"
Copy-Tree $pyHome (Join-Path $out "python")
# uv marks its Pythons externally managed; this copy is private to the bundle.
Remove-Item -Force -ErrorAction SilentlyContinue (Join-Path $out "python\Lib\EXTERNALLY-MANAGED")

$req = Join-Path $dist "requirements-offline.txt"
Invoke-Checked uv @("export", "--frozen", "--no-dev", "--no-emit-project", "--no-header", "-o", $req)
# torch/torchaudio +cu128 only exist on the PyTorch index; the hashes in $req pin every file,
# so letting uv pick across both indexes can't change what gets installed.
Invoke-Checked uv @("pip", "install", "--python", $py, "--link-mode", "copy",
                    "--extra-index-url", $cudaIndex, "--index-strategy", "unsafe-best-match", "-r", $req)
Remove-Item -Force $req
# ffmpeg for decoding uploads in any format: the app falls back to imageio-ffmpeg's binary
# when there is no ffmpeg on PATH and TTS_FFMPEG is empty.
Invoke-Checked uv @("pip", "install", "--python", $py, "--link-mode", "copy", "imageio-ffmpeg==0.6.0")

# 4. Models: download into the staging cache, then copy real files (no symlinks, no blobs)
#    into the bundle. Offline lookups only read refs\ and snapshots\.
$env:HF_HOME = $hfStaging
$env:HF_HUB_DISABLE_SYMLINKS_WARNING = "1"
# Plain HTTPS downloads; the Xet protocol was ~20x slower than plain HTTP on a slow link.
$env:HF_HUB_DISABLE_XET = "1"
$fetch = "import sys`nfrom huggingface_hub import snapshot_download`nfor r in sys.argv[1:]:`n    print(r, '->', snapshot_download(r, ignore_patterns=['gguf/*']))"
Invoke-Checked $py (@("-c", $fetch) + $repos)
Remove-Item Env:HF_HOME, Env:HF_HUB_DISABLE_XET
Copy-Tree (Join-Path $hfStaging "hub") (Join-Path $out "hf-cache\hub") @("blobs", ".locks")

# 5. Copy the app. .env stays behind: it belongs to this machine.
Copy-Tree (Join-Path $root "app") (Join-Path $out "app")
foreach ($f in @("README.md", ".env.example")) { Copy-Item $f $out }
if ($IncludeData -and (Test-Path "data")) { Copy-Tree (Join-Path $root "data") (Join-Path $out "data") }
Copy-Item (Join-Path $PSScriptRoot "offline-run-vieneu-tts-server.bat") (Join-Path $out "run-vieneu-tts-server.bat")

# 6. Smoke test from the bundle's Python alone (-I ignores the environment and user site).
Invoke-Checked $py @("-I", "-c", "import torch, torchaudio, onnxruntime, transformers, peft, vieneu, fastapi, uvicorn, imageio_ffmpeg, os; assert os.path.isfile(imageio_ffmpeg.get_ffmpeg_exe()); print('imports OK; torch', torch.__version__, 'CUDA build', torch.version.cuda, '; onnxruntime', onnxruntime.__version__)")

# 7. Zip it (bsdtar ships with Windows 10+ and writes zip64 for files over 4 GB).
if (-not $NoZip) {
    Write-Host "Zipping (several GB, takes a while)..."
    Push-Location $dist
    try { Invoke-Checked tar @("-a", "-c", "-f", "$name.zip", $name) } finally { Pop-Location }
    Write-Host ("Done: $zip ({0:N1} GB)" -f ((Get-Item $zip).Length / 1GB))
} else {
    Write-Host "Done: $out"
}
Write-Host "On the target: unzip, then double-click run-vieneu-tts-server.bat."
