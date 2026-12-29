# vieneu-tts-server

Text-to-speech HTTP server built on [VieNeu-TTS](https://github.com/pnnbao97/VieNeu-TTS) v3 Turbo (48 kHz).
It exposes an OpenAI-style `/v1/audio/speech` endpoint, following `tts-api.txt`.

## Run

On Windows, double-click `run-vieneu-tts-server.bat`. The first time, it installs uv,
Python, the packages and an ffmpeg, creates `.env` from `.env.example`, then starts the
server; later runs just start it.

To start it automatically when you log in, put a **shortcut** to the bat (not a copy: the
bat runs from its own folder) in the Startup folder: Win+R, `shell:startup`, then move the
shortcut there. Set the shortcut's Run option to Minimized to keep the window out of the
way. This starts it at log-in, not at boot; for a server that runs with nobody logged in,
use a Windows service or a Task Scheduler task set to "Run whether user is logged on or not".

### Watchdog (Windows)

To keep the server running unattended, double-click `start-watchdog-vieneu.bat` instead. It
installs everything on the first run, then runs the server in the background. Its window stays
open to show the watchdog's status; closing it doesn't stop anything.
`stop-watchdog-vieneu.bat` stops the watchdog and the server. The watchdog restarts the server when:

- it crashes or someone closes it: at once, then after 5 to 60 s if it keeps failing to start;
- `/health` reports an error three times in a row, e.g. a GPU worker that could not be rebuilt
  (see [GPU worker thread recovery](#gpu-worker-thread-recovery));
- `/health` gives no answer for `TTS_GPU_DRAIN_TIMEOUT` + 60 seconds (180 by default). It is
  this long because `/health` may be rebuilding the GPU worker.

Restarts are listed in `watchdog.log`; the server's own output goes to `server.log`. After
changing `.env`, run stop, then start. A restart also ends any LoRA training in progress; start
that training again from its page. To run the watchdog at log-in, make the Startup shortcut above point to
`start-watchdog-vieneu.bat`. Don't run `run-vieneu-tts-server.bat` at the same time: the
watchdog waits while another program uses the port.

By hand (any OS):

```sh
uv sync
cp .env.example .env      # optional: set TTS_API_KEY, HOST, PORT...
uv run python -m app.main # http://127.0.0.1:8122
```

The model weights download from Hugging Face on the first start. The server can run the model on the GPU (PyTorch/CUDA) or the CPU (ONNX Runtime). `TTS_DEFAULT_DEVICE` (auto, gpu or cpu) picks the device loaded at startup. A request can ask for the other device with `"device": "gpu"` or `"device": "cpu"`; that model loads on its first use and then stays loaded (`TTS_PRELOAD_ALL=1` loads both at startup).

### Machines without internet (Windows x64)

On a Windows x64 machine **with** internet, in the project folder:

```powershell
powershell -ExecutionPolicy ByPass -File packaging\make-offline-bundle.ps1             # add -IncludeData to bring data\ along
```

This writes `dist\vieneu-tts-server-offline.zip` (several GB). It contains a portable
Python with every package from `uv.lock` already installed (CUDA 12.8 PyTorch included),
the Hugging Face models in `hf-cache\`, `app\`, and a `run-vieneu-tts-server.bat` that
runs them in offline mode. The first build downloads about 8 GB; models are kept in
`dist\hf-staging\` for later builds. `-IncludeData` also copies `data\` (cloned voices,
LoRA sessions and trained LoRA voices); `-NoZip` skips the zip and leaves the folder.

On the target (Windows 10/11 or Windows Server 2016+, x64), which needs no uv, Python or
internet:

1. Unzip to a folder the server's account can write to, e.g. `C:\vieneu-tts-server`
   (not `C:\Program Files`: the server writes `data\` there).
2. Optional: copy `.env.example` to `.env` and edit it (`HOST=0.0.0.0` to serve the
   network, then also set `TTS_API_KEY`).
3. Double-click `run-vieneu-tts-server.bat`, or `start-watchdog-vieneu.bat` to run it in the
   background and restart it when it fails.

GPU: install an NVIDIA driver that supports CUDA 12.8 (R570 or newer; RTX 50xx needs
it anyway). The CUDA libraries come with the bundle. Without a usable GPU,
`TTS_DEFAULT_DEVICE=auto` runs on the CPU (ONNX). Uploads in formats other than
WAV/FLAC/OGG/MP3 are decoded by the bundled ffmpeg. AI-assisted LoRA voices still need
the phostt STT server at `TTS_STT_URL`; it has its own offline bundle.

If the zip came from a network share or download and Windows blocks the bat, run
`Get-ChildItem -Recurse C:\vieneu-tts-server | Unblock-File`.

To update, rebuild and replace the folder, keeping `.env` and `data\`.

## API

Requests need `Authorization: Bearer <TTS_API_KEY>` when `TTS_API_KEY` is set.

| Method | Path | Description |
|-|-|-|
| GET | `/v1/voices` | `{"object":"list","default":"<id>","data":[{"id","name","gender","description","featured","aliases","custom"}]}` |
| POST | `/v1/voices` | Clone a voice. Multipart: `name`, `file` (3-8 s of speech, WAV/FLAC/OGG, max 5 MB; longer clips are cut to 8 s), `denoise` (default true), `description`, `gender`. Returns the new voice; 409 if the name is taken |
| DELETE | `/v1/voices/{id}` | Remove a cloned or LoRA voice (403 for built-in voices, 404 if unknown) |
| GET, POST | `/v1/lora/sessions` | List LoRA sessions, or start one: `{"name","gender","description","mode"}`. `mode` is `record` (read the server's sentences, the default) or `import` (bring clips and transcripts) |
| GET, DELETE | `/v1/lora/sessions/{id}` | A session with its sentences, clips, `status` and training `progress`; delete it with its clips and model |
| PUT, GET, DELETE | `/v1/lora/sessions/{id}/clips/{i}` | Save (or retake) the recording of sentence `i` (multipart `file`, WAV/FLAC/OGG, 1-20 s), fetch it, or drop it (in import mode its transcript goes too) |
| POST | `/v1/lora/sessions/{id}/clips` | Import mode: add a clip, multipart `file` + `text` (its transcript) |
| PATCH | `/v1/lora/sessions/{id}/sentences/{i}` | Import mode: `{"text"}` fixes a transcript |
| POST | `/v1/lora/sessions/{id}/train` | `{"denoise"}`: queue training once every sentence is recorded (import mode: at least 5 clips) |
| POST | `/v1/audio/speech` | `{"model","voice","input","response_format","stream_format","sample_rate","device"}` plus sampling fields (below) returns audio; `X-Device` says which device ran it |
| GET | `/v1/models` | Model info: `backend`, `max_streams`, `response_formats`, `stream_formats`, `sample_rates`, devices |
| GET | `/` | Browser test page: pick a voice, type text, play it streamed (pcm) or as a WAV file |
| GET | `/lora` | LoRA page: record the sentences one by one (retake any) or import clips with transcripts, then train and try the voice |
| GET | `/guide` | API guide: endpoints, request fields and copyable curl / Python / JavaScript samples |
| GET | `/health` | Liveness check with `backend`, `max_streams`, `active`, `waiting`, `sample_rate`. Returns 503 while the model loads, and 503 `"status": "down"` with `errors` when a GPU worker thread died and could not be rebuilt (see below) |

`response_format`:
- `wav` (the default): one complete WAV file with correct RIFF/data sizes.
- `pcm`: a stream of 16-bit little-endian mono samples. The sample rate is in the `X-Sample-Rate` header.

Other `/v1/audio/speech` fields (all optional):

| Field | Default | Meaning |
|-|-|-|
| `stream_format` | `audio` | `audio` sends raw bytes. `sse` sends `text/event-stream` events `{"type":"speech.audio.delta","audio":"<base64>"}`, then `{"type":"speech.audio.done","usage":{"output_samples","sample_rate","seconds"}}`. With `wav`, the first delta is a WAV header with unknown sizes |
| `sample_rate` | `48000` | `48000`, `24000`, `16000` or `8000`; lower rates are resampled on the server |
| `temperature` | `0.8` | 0 to 2 |
| `top_k` | `25` | 1 to 1024 |
| `top_p` | `0.95` | above 0, up to 1 |
| `repetition_penalty` | `1.2` | 1 to 2 |
| `max_chars` | `256` | 64 to 512; the longest text chunk generated in one pass |
| `speed`, `instructions` | - | Accepted for OpenAI compatibility and ignored |

Blank `input` (only spaces) returns empty audio rather than an error.

If you leave out `voice`, the server uses the default voice (`TTS_DEFAULT_VOICE`, or the model's own default). The server does not rewrite numbers, dates or times as words, so write them out (for example "mười giờ" instead of "10:00").

```sh
curl -X POST http://127.0.0.1:8122/v1/audio/speech \
  -H "Authorization: Bearer $TTS_API_KEY" -H "Content-Type: application/json" \
  -d '{"model":"vieneu-v3-turbo","voice":"Mai Anh","input":"Xin chào, đây là thông báo thử.","response_format":"wav"}' \
  --output out.wav
```

Cloned voices are saved in `TTS_VOICES_DIR` (default `./data/voices`): `custom_voices.json` holds each voice's speaker embedding and reference codes, and `clips/` keeps the trimmed reference clip. They load again at startup, on both devices. Back up that folder when you redeploy.

Errors use OpenAI's shape: `{"error":{"message","type","code"}}`. The server returns 400 for bad input or an unknown voice, 401 for a bad key, and 429 when it is busy.

## LoRA voices

A LoRA voice is the model fine-tuned on one speaker, which tracks the voice more closely than a clone. On the `/lora` page the speaker reads 14 short sentences (about a minute). Each sentence is its own clip, so a mistake only costs one retake. Then they press Start training. The **Import files** tab takes existing recordings instead: audio files of one sentence each (1-20 s) and their transcripts, either one `.txt` per audio file with the same name, one text file with a line per audio file, or a `metadata.csv`-style `name|text` file. The page pairs them, refuses mismatched counts, and shows the pairs for checking before upload. Training follows VieNeu-TTS's [`finetune/`](https://github.com/pnnbao97/VieNeu-TTS/tree/main/finetune) pipeline: each clip is denoised and trimmed, LoRA is trained on the backbone, and the merged model is saved with the voice's speaker embedding. It runs in a separate process, one job at a time, and takes about a minute on an RTX 5060. When it finishes, the voice is listed in `/v1/voices` with `"lora": true` and is used by name like any other voice.

- LoRA voices need a CUDA GPU, for both training and speech. A request for one with `"device": "cpu"` returns 400.
- Each voice is a full model (about 250 MB on disk). It loads on the GPU on first use; `TTS_LORA_MAX_LOADED` (default 1) caps how many stay loaded.
- Sessions, clips and models live in `TTS_LORA_DIR` (default `./data/lora`). Back it up with `data/voices`. If the server restarts during training, that session is marked failed and can be trained again.
- Training settings: `TTS_LORA_EPOCHS`, `TTS_LORA_LR`, `TTS_LORA_RANK`, `TTS_LORA_BATCH` (see `.env.example`). By default the number of epochs follows the data: 25 for 14 clips, down to upstream's 3 for 100 clips or more. Upstream recommends 10-30 minutes of audio for best results; one minute is the quick start.

### AI-assisted LoRA voices

The `/lora-auto` page builds a LoRA voice from **one long recording of one speaker**, such as an audiobook chapter or a lecture. The server decodes it with ffmpeg and splits it at the pauses into clips of about 3-15 s. It sends each clip to a speech-to-text server ([phostt](https://github.com/ekhodzitsky/phostt)-compatible: `POST /transcribe` returns `{"text"}`), and adds the clips with their transcripts to an import session. Clips with no speech are dropped. The page then lists every clip with a play button and an editable transcript, and flags the clips whose word count looks wrong for their length. Fix or remove them, then train as usual. The transcripts come from speech recognition, so the review matters: the model learns exactly what they say.

- `TTS_STT_URL` (default `http://localhost:8123`) is the speech-to-text server; the page shows whether it is reachable.
- `TTS_AUTO_MAX_MB` (default 500) caps the upload, and `TTS_AUTO_MAX_MINUTES` (default 120) caps how much of the recording is used.
- ffmpeg decodes any audio or video format; set `TTS_FFMPEG` when it is not on `PATH`. Without ffmpeg, only WAV, FLAC, OGG and MP3 work.
- API: `POST /v1/lora/auto` (multipart `file`, `name`, `gender`, `description`) creates the session in status `transcribing`; `GET /v1/lora/sessions/{id}` reports progress under `auto`.

## GPU worker thread recovery

All GPU synthesis runs on one worker thread inside VieNeu (the "stream scheduler"). If that thread hits an error, the library stops it for good, and every request fails with `synthesis failed: stream scheduler is down` while the process keeps running. The server now rebuilds the thread on the next speech request or `/health` call, checks it with a short warm-up synthesis, and logs `stream scheduler died (...)` with the cause. `/health` reports the rebuild count and last error under `scheduler`.

A CUDA error that breaks the GPU context makes every rebuild die again. After `TTS_SCHEDULER_MAX_RESTARTS` rebuilds (default 3) within `TTS_SCHEDULER_RESTART_WINDOW` seconds (default 600), the engine is marked down: speech requests and `/health` return 503, and the process must be restarted. The [watchdog](#watchdog-windows) does that.

Loading a GPU model records CUDA graphs. That covers the first request for a LoRA voice, the first request for the other device, and the rebuild above. While graphs are being recorded, GPU work in any other thread fails with `CUDA error: operation not permitted when stream is capturing`. That error used to kill the default voice's worker thread whenever someone picked a LoRA voice during a live request. The server now pauses GPU speech for these loads: new requests wait, and running ones finish, up to `TTS_GPU_DRAIN_TIMEOUT` seconds (default 120). The load then runs alone, and speech resumes. If running requests don't finish in time, that load answers 503 and the running requests are left alone. LoRA training is not paused, so avoid loading a LoRA voice while training runs.
