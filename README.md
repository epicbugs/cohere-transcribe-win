# cohere-transcribe-win

A **Windows 10/11 fork** of [simonw/cohere-transcribe-ui](https://github.com/simonw/cohere-transcribe-ui): a local web UI for the [Cohere Transcribe 2](https://huggingface.co/CohereLabs/cohere-transcribe-2.0) speech recognition models, [Nano](https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano) (450M) and [Full](https://huggingface.co/CohereLabs/cohere-transcribe-2.0) (2B), plus a dictation hotkey.

Everything stays on your machine: ffmpeg decodes locally, the server listens on `127.0.0.1` and the model runs on your own CPU or GPU. No audio leaves the box.

The web UI, the HTTP API and the feature set are Simon Willison's work - see his [background post](https://simonwillison.net/2026/Dec/7/transcribe-2/) and [video demo](https://www.youtube.com/watch?v=Zru_YHvgCFM) for the original project. This fork adds the Windows install path, backend selection, ffmpeg resolution, background-task wrappers and a Copilot CLI `/voice` shim; [Changes from upstream](#changes-from-upstream) lists every difference, and the original macOS/Linux instructions live in the [upstream README](https://github.com/simonw/cohere-transcribe-ui).

## Requirements

- Windows 10/11 and PowerShell 5.1+
- 64-bit Python 3.11+ - `winget install Python.Python.3.12` if you have none
- 8 GB of RAM, or 16 GB to use `-Full` (both models resident is about 10 GB); an NVIDIA GPU is optional, CPU works but is slower
- `ffmpeg` is optional: the setup script installs the `imageio-ffmpeg` wheel, and `--ffmpeg`, `%FFMPEG_BIN%` or `PATH` win when present

## Install and run

```powershell
git clone https://github.com/epicbugs/cohere-transcribe-win
cd cohere-transcribe-win
.\setup-windows.ps1     # .venv, torch for the detected backend, deps, ffmpeg, prefetch Nano
.\run-windows.ps1       # serves http://127.0.0.1:8777/
```

Open http://127.0.0.1:8777/. This serves the Nano model only (a 0.9 GB download the first time); `.\setup-windows.ps1 -Full` and `.\run-windows.ps1 -Full` add the Full 2B model (4.3 GB), which brings a model picker and a *Compare models* button.

To keep it running in the background - it starts at logon and survives closing the terminal:

```powershell
.\install-server-task.ps1          # -Status, -Stop, -Uninstall and -Publish available
```

Dictation into any window, if you want it:

```powershell
.\dictate.ps1 -Listen   # Ctrl+Alt+Space toggles recording; the transcript is pasted
.\dictate.ps1           # one-shot: record until Enter, then print and copy
```

To point Copilot CLI's `/voice` at this server instead of a cloud service, see [copilot-voice-shim/](copilot-voice-shim/) and the *Talking to Copilot CLI with the Cohere model* section of [WINDOWS.md](WINDOWS.md).

[WINDOWS.md](WINDOWS.md) is the detailed guide: the backend matrix (CPU / CUDA / ROCm / DirectML status), ffmpeg resolution order, the Hugging Face symlink disk-usage gotcha, measured CPU speed, microphone-over-HTTPS notes, keeping the server running and troubleshooting.

## Options

`run-windows.ps1` wraps the common ones and passes anything else to `server.py` through `-Extra`:

- `-Full` / `--full` - also load the Full 2B model. It loads in the background and becomes selectable when ready.
- `-BindAddress` / `--host` - address to listen on (default `127.0.0.1`)
- `-Port` / `--port` - port to listen on (default `8777`)
- `-Device` / `--device` - `auto`, `cpu`, `cuda` or `dml` (experimental AMD/Intel GPU path; falls back to CPU with the reason printed). `mps` exists in `server.py` but this fork does not target Apple hardware.
- `-Threads` / `--threads` - CPU threads for inference (default: PyTorch's choice, which is usually best)
- `--ffmpeg` - path to an ffmpeg binary (default: `%FFMPEG_BIN%`, then `PATH`, then the bundled `imageio-ffmpeg` build)
- `--download-only` - download the weights and exit

## Using it

- **Transcribe a file**: drop an audio or video file on the page (or use *Choose file*), pick a language and mode (and a model, with `--full`), then click *Transcribe*.
- **Record**: *Record from microphone* records a clip, then transcribes it when you stop.
- **Live transcription**: transcribes as you speak. Text updates about every 0.3s, corrections flash, and text turns solid once committed after a pause.
- **Compare models** (with `--full`): runs Nano and Full on the same audio and highlights where the transcripts differ.
- With *Word timestamps* on, click any word (or table row) to play from that point. Download the result as SRT or JSON.

Language can be set or auto-detected; pick it explicitly for clips under about 4 seconds. *Verbatim* keeps fillers like "uh"; *Clean* removes them.

## Using it from other devices

Browsers only allow microphone access over HTTPS (or on localhost). With [Tailscale](https://tailscale.com/), you can serve it over HTTPS to your tailnet - the command is the same in PowerShell as in a Unix shell:

```powershell
tailscale serve --bg --https=8777 http://127.0.0.1:8777
```

Then open `https://<your-machine>.<your-tailnet>.ts.net:8777/`. Stop serving with `tailscale serve --https=8777 off`.

## Changes from upstream

This is a fork of [simonw/cohere-transcribe-ui](https://github.com/simonw/cohere-transcribe-ui), modified for Windows 10/11. In the terms of Apache 2.0 section 4(b), the changes are:

- `server.py` - new `--device auto|cpu|cuda|mps|dml`, `--threads`, `--ffmpeg` and `--download-only` options; the device and the ffmpeg binary are resolved once and reported in `/info`; ffmpeg is found via the flag, then `%FFMPEG_BIN%`, then `PATH`, then the `imageio-ffmpeg` wheel, and a missing one exits with a readable message instead of a traceback; ffmpeg runs with `CREATE_NO_WINDOW` so no console window flashes up; live partials back off (`self.partial_every`) so hardware slower than realtime does not grow the backlog without bound.
- `README.md` - rewritten to present this repository as the Windows fork. The upstream macOS/Linux instructions are deliberately not duplicated here; they are in the [upstream README](https://github.com/simonw/cohere-transcribe-ui).
- Added as new files: [WINDOWS.md](WINDOWS.md), `setup-windows.ps1`, `run-windows.ps1`, `serve-hidden.ps1`, `install-server-task.ps1`, `dictate.ps1`, `requirements-windows.txt` and `copilot-voice-shim/` - a C# shim that lets Copilot CLI's `/voice` dictate through this server.
- Nothing else in the upstream tree is touched: `index.html` and the `fly/` deployment are byte-identical.

Upstream remains the source of the Unix-side behaviour, so fixes there apply here too.

## macOS and Linux

Not what this fork is for, but nothing was taken away: the `server.py` changes are additive and the Unix path behaves as upstream wrote it. Install and run it the way the [upstream README](https://github.com/simonw/cohere-transcribe-ui) describes (`uv venv`, `uv pip install`, `.venv/bin/python server.py`).

## License

Apache 2.0, see [LICENSE](LICENSE). The Cohere Transcribe 2 models are also released under Apache 2.0.

## Screenshot

![Screenshot of the Cohere Transcribe 2 web page after a live transcription. A dashed drop zone reads "Drop an audio or video file here" with Choose file, Record from microphone and Live transcription buttons. Below are dropdowns set to Model: Nano (450M), Language: Auto-detect and Mode: Verbatim (keep fillers), a checked Word timestamps box, and Transcribe and Compare models buttons. An audio player holds the 6-second recording, a status line reads "Live: 6.6s of audio, 1 committed segment(s)", and the transcript says "This is a quick demo of live transcription." Copy text, Download SRT and Download JSON buttons sit above a collapsed Details section and a Word timestamps table, which starts with a 1.28 second pause followed by "This" from 1.28 to 1.73 seconds, "is" from 1.81 to 1.95 and "a" from 1.95 to 2.07.](cohere-transcribe-ui.webp)