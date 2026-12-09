# cohere-transcribe-ui

A local web UI for the [Cohere Transcribe 2](https://huggingface.co/CohereLabs/cohere-transcribe-2.0) speech recognition models: [Nano](https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano) (450M) and Full (2B).

Here's [background on this project](https://simonwillison.net/2026/Dec/7/transcribe-2/) and [a video demo on YouTube](https://www.youtube.com/watch?v=Zru_YHvgCFM).

## Requirements

- Python 3.11+ (tested on 3.12, 3.14 and 3.15) and [uv](https://docs.astral.sh/uv/)
- `ffmpeg` on your `PATH`
- An Apple Silicon Mac or NVIDIA GPU is recommended; CPU works but is slower

## Install

The models need the `main` branch of `transformers` until the next release:

```bash
uv venv --python=3.12
uv pip install "transformers[torch,audio] @ git+https://github.com/huggingface/transformers" \
  starlette uvicorn python-multipart websockets
```

A release with `cohere_asr_v2` support has since shipped to PyPI, so the following
works too and avoids tracking `main`:

```bash
uv pip install "transformers[torch,audio]>=5.27.0" starlette uvicorn python-multipart websockets
```

## Run

```bash
.venv/bin/python server.py
```

Then open http://127.0.0.1:8777/

This serves the Nano model only (a 0.9 GB download the first time).

Options:

- `--full` - also load the Full 2B model (a 4.3 GB download the first time). This adds a model picker and a *Compare models* button. The Full model loads in the background and becomes selectable when ready.
- `--host` - address to listen on (default `127.0.0.1`)
- `--port` - port to listen on (default `8777`)
- `--device` - `auto`, `cpu`, `cuda` or `dml` (experimental AMD/Intel GPU path; falls back to CPU)
- `--threads` - CPU threads for inference (default: PyTorch's choice, which is usually best)
- `--ffmpeg` - path to an ffmpeg binary (default: `%FFMPEG_BIN%`, then `PATH`, then the bundled build)
- `--download-only` - download the weights and exit

## Windows

Windows 10/11 is supported. Use the PowerShell scripts instead of the bash commands above:

```powershell
.\setup-windows.ps1     # creates .venv, installs torch + deps, resolves ffmpeg, prefetches Nano
.\run-windows.ps1       # serves http://127.0.0.1:8777/
.\dictate.ps1 -Listen   # optional: Ctrl+Alt+Space dictation into any window (pastes the transcript)
```

To keep the server running in the background — it starts at logon and survives closing the terminal:

```powershell
.\install-server-task.ps1          # -Status, -Stop, -Uninstall available
```

See [WINDOWS.md](WINDOWS.md) for the backend matrix (CPU / CUDA / ROCm / DirectML status), ffmpeg resolution order, the Hugging Face symlink disk-usage gotcha, measured CPU speed, microphone-over-HTTPS notes, dictation setup, keeping the server running and troubleshooting.

## Using it

- **Transcribe a file**: drop an audio or video file on the page (or use *Choose file*), pick a language and mode (and a model, with `--full`), then click *Transcribe*.
- **Record**: *Record from microphone* records a clip, then transcribes it when you stop.
- **Live transcription**: transcribes as you speak. Text updates about every 0.3s, corrections flash, and text turns solid once committed after a pause.
- **Compare models** (with `--full`): runs Nano and Full on the same audio and highlights where the transcripts differ.
- With *Word timestamps* on, click any word (or table row) to play from that point. Download the result as SRT or JSON.

Language can be set or auto-detected; pick it explicitly for clips under about 4 seconds. *Verbatim* keeps fillers like "uh"; *Clean* removes them.

## Using it from other devices

Browsers only allow microphone access over HTTPS (or on localhost). With [Tailscale](https://tailscale.com/), you can serve it over HTTPS to your tailnet:

```bash
tailscale serve --bg --https=8777 http://127.0.0.1:8777
```

Then open `https://<your-machine>.<your-tailnet>.ts.net:8777/`. Stop serving with `tailscale serve --https=8777 off`.

## Changes from upstream

This is a fork of [simonw/cohere-transcribe-ui](https://github.com/simonw/cohere-transcribe-ui), modified for Windows 10/11. In the terms of Apache 2.0 section 4(b), the changes are:

- `server.py` - new `--device auto|cpu|cuda|mps|dml`, `--threads`, `--ffmpeg` and `--download-only` options; the device and the ffmpeg binary are resolved once and reported in `/info`; ffmpeg is found via the flag, then `%FFMPEG_BIN%`, then `PATH`, then the `imageio-ffmpeg` wheel, and a missing one exits with a readable message instead of a traceback; ffmpeg runs with `CREATE_NO_WINDOW` so no console window flashes up; live partials back off (`self.partial_every`) so hardware slower than realtime does not grow the backlog without bound.
- `README.md` - the *Windows* section and this one.
- Added as new files: [WINDOWS.md](WINDOWS.md), `setup-windows.ps1`, `run-windows.ps1`, `serve-hidden.ps1`, `install-server-task.ps1`, `dictate.ps1`, `requirements-windows.txt` and `copilot-voice-shim/` - a C# shim that lets Copilot CLI's `/voice` dictate through this server.
- Nothing else in the upstream tree is touched: `index.html` and the `fly/` deployment are byte-identical.

Upstream remains the source of the Unix-side behaviour, so fixes there apply here too.

## License

Apache 2.0, see [LICENSE](LICENSE). The Cohere Transcribe 2 models are also released under Apache 2.0.

## Screenshot

![Screenshot of the Cohere Transcribe 2 web page after a live transcription. A dashed drop zone reads "Drop an audio or video file here" with Choose file, Record from microphone and Live transcription buttons. Below are dropdowns set to Model: Nano (450M), Language: Auto-detect and Mode: Verbatim (keep fillers), a checked Word timestamps box, and Transcribe and Compare models buttons. An audio player holds the 6-second recording, a status line reads "Live: 6.6s of audio, 1 committed segment(s)", and the transcript says "This is a quick demo of live transcription." Copy text, Download SRT and Download JSON buttons sit above a collapsed Details section and a Word timestamps table, which starts with a 1.28 second pause followed by "This" from 1.28 to 1.73 seconds, "is" from 1.81 to 1.95 and "a" from 1.95 to 2.07.](cohere-transcribe-ui.webp)
