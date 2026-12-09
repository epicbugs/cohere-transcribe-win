# Running `cohere-transcribe-ui` on Windows 10/11

This is the Windows port of [simonw/cohere-transcribe-ui](https://github.com/simonw/cohere-transcribe-ui),
kept in the fork [epicbugs/cohere-transcribe-win](https://github.com/epicbugs/cohere-transcribe-win)
— the upstream repository does not contain any of the files below.
The upstream app is one Python file (`server.py`) plus one static page (`index.html`), so the port is
small: `server.py` grew a portable device/ffmpeg layer, and everything Windows-specific lives in
`setup-windows.ps1`, `run-windows.ps1` and this document.

`index.html` is unchanged — it already works in Edge, Chrome and Firefox, and `http://localhost` is a
secure context, so microphone capture and `AudioWorklet` work without a certificate.

## Requirements

| Item | Notes |
|------|-------|
| Windows 10 21H2+ or Windows 11 | Tested on Windows 11 26200. |
| Python 3.11 – 3.14, 64-bit | `python.org` installer or the Microsoft Store build. Python **3.14 works**: torch 2.15 publishes `cp314-win_amd64` wheels. |
| ~10 GB free disk | venv (~3 GB with torch) + Nano weights, plus a mirror copy if Developer Mode is off (see [Hugging Face symlinks](#hugging-face-symlinks-and-disk-usage)). |
| ffmpeg | Optional. Installed from PATH if present, otherwise the `imageio-ffmpeg` wheel supplies a static build. |
| 8 GB+ RAM | Nano at float32 peaks around 1.8 GB RSS; the 2B model needs considerably more. |

No GPU is required. CPU inference is the supported baseline; see the [backend matrix](#compute-backends).

## Quick start

```powershell
git clone https://github.com/epicbugs/cohere-transcribe-win.git
cd cohere-transcribe-win

# One-time: create .venv, install torch + deps, resolve ffmpeg, prefetch Nano weights
.\setup-windows.ps1

# Start the server (opens http://127.0.0.1:8777/)
.\run-windows.ps1
```

If PowerShell refuses to run the scripts:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\setup-windows.ps1
```

Then open <http://127.0.0.1:8777/>.

To keep the server available without holding a terminal open (needed before you rely on dictation),
register it as a logon task instead:

```powershell
.\install-server-task.ps1          # see "Keep the server running" below
```

Add `-Publish` to run the task from `%LOCALAPPDATA%\Programs\cohere-transcribe-win\server\` instead
of the checkout, so the clone can be deleted afterwards.

### What `setup-windows.ps1` does

1. Finds a 64-bit Python ≥ 3.11 (`py -3.13`, `-3.12`, `-3.11`, `-3.14`, then `python`) unless `-Python` is given.
2. Creates the virtual environment (`-Venv .venv` by default).
3. Upgrades pip, then installs `torch`/`torchaudio` from the index that matches the chosen backend.
4. Installs `requirements-windows.txt` (`transformers[torch]>=5.27`, `accelerate`, `starlette`, `uvicorn`, ...).
5. Resolves ffmpeg — `%FFMPEG_BIN%`, then PATH, then the `imageio-ffmpeg` wheel — and prints which one won.
6. Prefetches the model snapshot with `server.py --download-only` (skip with `-SkipModels`).
7. Prints the resolved Python, torch version, device and the next commands.

Common variants:

```powershell
.\setup-windows.ps1 -Full                  # also download the 2B model (4.3 GB)
.\setup-windows.ps1 -TorchBackend cuda     # NVIDIA GPU (cu130 index)
.\setup-windows.ps1 -SkipModels            # deps only, download weights on first run
.\setup-windows.ps1 -InstallFfmpeg         # winget install Gyan.FFmpeg first
.\setup-windows.ps1 -Python C:\Python312\python.exe
```

### What `run-windows.ps1` does

A thin wrapper around `.venv\Scripts\python.exe server.py` that sets `HF_HUB_DISABLE_SYMLINKS_WARNING=1`
and `PYTHONUTF8=1`, then forwards arguments:

```powershell
.\run-windows.ps1                      # Nano on CPU, 127.0.0.1:8777
.\run-windows.ps1 -Full                # enable the Nano/Full model picker
.\run-windows.ps1 -Threads 8           # cap inference threads
.\run-windows.ps1 -BindAddress 0.0.0.0 -Port 9000
.\run-windows.ps1 -Device cpu -Extra --ffmpeg 'C:\ffmpeg\bin\ffmpeg.exe'
```

`-BindAddress` rather than `-Host`: `$Host` is a read-only automatic variable in PowerShell, so a `-Host`
parameter would collide with it.

You can always skip the wrapper and call the interpreter directly:

```powershell
.\.venv\Scripts\python.exe server.py --host 127.0.0.1 --port 8777 --threads 8
```

## New command-line options

| Option | Purpose |
|--------|---------|
| `--device {auto,cpu,cuda,mps,dml}` | `auto` = Metal → CUDA → CPU (upstream order). `dml` tries the experimental DirectML path and falls back to CPU with the reason printed. |
| `--threads N` | `torch.set_num_threads(N)`. Useful on hybrid CPUs (P/E cores) and to leave headroom for the UI. |
| `--ffmpeg PATH` | Force a specific ffmpeg binary. Precedence: this flag → `%FFMPEG_BIN%` → PATH → `imageio-ffmpeg`. |
| `--download-only` | Fetch the enabled snapshot(s) and exit; does not touch ffmpeg or the device layer. |

`GET /info` reports the resolved `device` (e.g. `cpu (16 threads)`) and `ffmpeg` path, which makes
"why is it slow / why does upload fail" answerable from the browser.

## Compute backends

| Backend | Windows status | How to get it |
|---------|----------------|---------------|
| **CPU** | **Supported, default.** float32, uses all logical cores unless `--threads` says otherwise. | `.\setup-windows.ps1` |
| **NVIDIA CUDA** | Supported. | `.\setup-windows.ps1 -TorchBackend cuda` (needs a recent NVIDIA driver). |
| **AMD via DirectML** | **Blocked upstream, not by this port.** | `--device dml` — see below. |
| **AMD via ROCm** | Experimental, untested here. | `-TorchBackend rocm` (nightly `gfx110X` wheels). |
| **Apple Metal (MPS)** | N/A on Windows (kept for parity). | — |

### Why DirectML is blocked

`torch-directml` has not shipped since **`0.2.5.dev240914` (September 2024)**. That release
hard-pins `torch==2.4.1`, and the newest wheel is `cp312`. The Cohere ASR v2 architecture first
appears in **transformers 5.27**, which requires `torch>=2.6`. The two constraints cannot be satisfied
at once, so there is no DirectML path that can load these models today.

The port still ships the code path: `--device dml` attempts `import torch_directml`, and when that
fails it prints why and runs on CPU instead of refusing to start. If AMD ever publishes a wheel
against torch ≥ 2.6, `--device dml` starts working without a code change.

### AMD via ROCm (experimental)

AMD's nightly index (`https://rocm.nightlies.amd.com/v2/gfx110X-all/`) does serve Windows torch
wheels, and ROCm builds present themselves as `torch.cuda`, so no app code changes are needed:

```powershell
.\setup-windows.ps1 -TorchBackend rocm
.\run-windows.ps1
```

Caveats: nightlies only (`--pre`), large downloads, and Radeon 780M-class integrated GPUs
(`gfx1103`) are not reliably supported. Discrete RDNA3 (`gfx1100`/`gfx1101`) has the best odds.
Treat a failure as expected and fall back to CPU.

## ffmpeg

Uploads are decoded by piping bytes into ffmpeg (`-f f32le -ac 1 -ar 16000`); ffmpeg is only needed
for `/transcribe`, not for live microphone capture (the browser already resamples to 16 kHz float32).

Resolution order, first hit wins:

1. `--ffmpeg <path>`
2. `%FFMPEG_BIN%`
3. `ffmpeg.exe` on `PATH`
4. The static build shipped inside the `imageio-ffmpeg` wheel (installed by `requirements-windows.txt`)

So a machine with no ffmpeg at all still works. If you prefer a real install (faster startup, more
codecs, no extra wheel):

```powershell
winget install --id Gyan.FFmpeg -e --accept-source-agreements --accept-package-agreements
# or: choco install ffmpeg
```

A freshly installed ffmpeg is only visible to shells started after the install, so reopen your
terminal. Confirm with `ffmpeg -version`, then check `http://127.0.0.1:8777/info` — the `ffmpeg` field
must point at the binary you expect.

## Dictation: talk instead of typing

`dictate.ps1` is a small client that turns this server into a system-wide dictation tool. It records
your microphone with ffmpeg (DirectShow), POSTs the clip to `/transcribe`, and puts the text on the
clipboard — optionally pasting it into the window you were typing in.

```powershell
.\dictate.ps1                 # speak, press Enter; text is printed and copied
.\dictate.ps1 -Seconds 5      # fixed length, non-interactive
.\dictate.ps1 -File C:\clips\note.wav -Language de
.\dictate.ps1 -ListDevices    # DirectShow audio capture devices
.\dictate.ps1 -Listen         # Ctrl+Alt+Space toggles; text is pasted into the focused window
```

Options: `-Server` (default `http://127.0.0.1:8777`), `-Device` (DirectShow audio device, defaults to
the first one), `-Language` (`en`, or any of the 14 supported codes), `-Mode verbatim|clean`,
`-Model nano|full`, `-Gain <dB>` (boost a quiet microphone before transcription), `-Paste` (one-shot
mode; `-Listen` pastes by default, `-NoPaste` turns it off), `-Ffmpeg <path>`, `-Hotkey` (the
`-Listen` toggle, default `Ctrl+Alt+Space`; see below), `-TestPaste` (checks
the paste plumbing without touching the microphone — see Troubleshooting).

### Talking to Copilot CLI with the Cohere model

Copilot CLI's own `/voice` mode transcribes with Foundry Local and this build documents no setting
for a custom speech-to-text endpoint. There are two ways to dictate with *this* model.

**Inside `/voice` itself** — [`copilot-voice-shim`](copilot-voice-shim/README.md) replaces the
Foundry helper with one that posts to this server, so Ctrl+Space and `/voice on` work as normal:

```powershell
cd copilot-voice-shim
dotnet publish -c Release -r win-x64 --self-contained false -p:PublishSingleFile=true -o out
.\install-voice-shim.ps1     # restart Copilot CLI afterwards
```

It is a swap of the file Copilot names in `prebuilds\win32-x64\copilot-voice.path`, so it goes away
with `.\uninstall-voice-shim.ps1` and **must be re-installed after every Copilot CLI update** — each
new version folder ships its own content-hashed helper name and its own pointer, so voice silently
falls back to Foundry Local until the script is re-run. The installer copies the exe to
`%LOCALAPPDATA%\Programs\cohere-transcribe-win\` and points the pointer there, so the clone can be
moved or deleted afterwards; it also launch-tests the copy and refuses to finish if Defender blocks
it (see [Defender ASR can block the voice helper](#defender-asr-can-block-the-voice-helper)).
`-InRepo` keeps the exe in `out\` instead. See that folder's README for the other flags, the protocol
and the limits (one model, no word-by-word streaming).

**Anywhere, with a hotkey** — run the toggle listener and let it paste into whatever has focus:

```powershell
.\run-windows.ps1                                          # leave the server running
powershell -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File .\dictate.ps1 -Listen
```

In any window: press **Ctrl+Alt+Space**, speak, press **Ctrl+Alt+Space** again. A short high beep
means recording started, a low one means it stopped. The text is copied to the clipboard and pasted
into the window that had focus — in the CLI prompt, review it and press Enter to send.

#### Matching Copilot's own gesture

If you want the same feel as Copilot's built-in voice mode, run the listener on Ctrl+Space:

```powershell
powershell -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File .\dictate.ps1 -Listen -Hotkey Ctrl+Space
```

Any combination of `Ctrl`, `Alt`, `Shift` and `Win` with a letter, digit, `F1`–`F24`, `Space`, `Enter`
or `Tab` works (`-Hotkey Win+Alt+D`, for example). Two caveats before you pick Ctrl+Space:

- A global hotkey beats the app underneath, so Ctrl+Space stops working for IDE completion and for
  IME input switching while the listener runs.
- Copilot's built-in Ctrl+Space is separate. With voice mode off it is inert, so there is no clash;
  if you ever turn `/voice` on, both handlers will fire on the same keys.

That is why the default stays `Ctrl+Alt+Space`.

To start the listener at login, put a shortcut in `shell:startup` (`Win+R` → `shell:startup`) with:

```
powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "C:\path\to\dictate.ps1" -Listen
```

A hidden instance has no window to watch, so send its output somewhere you can read:

```powershell
$dir = "$env:TEMP\cohere-dictate"; New-Item -ItemType Directory -Force $dir | Out-Null
$p = Start-Process powershell.exe -ArgumentList '-NoProfile','-WindowStyle','Hidden','-ExecutionPolicy','Bypass',
     '-File',"$PWD\dictate.ps1",'-Listen' -RedirectStandardOutput "$dir\listener.log" `
     -RedirectStandardError "$dir\listener.err.log" -PassThru
$p.Id | Set-Content "$dir\listener.pid"
Get-Content "$dir\listener.log"   # should say "listening on Ctrl+Alt+Space (thread N)"
Stop-Process -Id (Get-Content "$dir\listener.pid")   # to stop it later
```

### Keep the server running

A server started from a terminal dies with that terminal, and dictation then fails with a connection
error. `install-server-task.ps1` registers a hidden scheduled task that starts it at logon instead:

```powershell
.\install-server-task.ps1              # register + start now, running from this checkout
.\install-server-task.ps1 -Publish     # also copy the runtime out, then run from the copy
.\install-server-task.ps1 -Status      # task state, launcher path, server pid, log paths
.\install-server-task.ps1 -Stop        # stop the task and the server it owns
.\install-server-task.ps1 -Uninstall   # remove the task
```

By default the task runs `serve-hidden.ps1` from this checkout, so the repository stays load-bearing:
delete or move it and dictation fails with a connection error. `-Publish` removes that dependency by
mirroring the runtime — `server.py`, `index.html`, `serve-hidden.ps1` and the virtual environment —
into `%LOCALAPPDATA%\Programs\cohere-transcribe-win\server\` and registering the task against the
copy. That is about 1 GB, because the venv is 800 MB of torch and transformers; the 5 GB of model
weights are not copied, they stay in `%USERPROFILE%\.cache\huggingface`.

The copy is a mirror, not a link, so **re-run `-Publish` after editing `server.py` or
`index.html`** — the task keeps serving the old code until you do. `-ServerRoot <path>` registers
against a runtime somewhere else without copying anything. Both copies of the venv work regardless of
where they sit, since `python.exe` reads `pyvenv.cfg` next to itself, but the generated
`Scripts\activate.ps1` still names the checkout — call `.venv\Scripts\python.exe` directly if in
doubt.

The two modes are interchangeable and nothing is thrown away by switching: a plain
`.\install-server-task.ps1` puts the task back on the checkout (useful while editing `server.py`,
when you want every change live without a re-publish), and `-Publish` sends it back to the copy.
`-Status` prints the launcher the task actually uses, so you never have to guess which one is live.

The task runs as you, with a limited token, only while you are logged on, 20 s after logon. It
refuses a second copy (it checks `/info` first), so running it twice cannot break the port, and it
does not touch the logs when the server is already up.

Server output goes to `%TEMP%\cohere-transcribe\`:

| File | Contents |
|------|----------|
| `launcher.log` | start/stop events, including "already answering" refusals |
| `server.out.log` | ffmpeg path, device, model load, request lines |
| `server.err.log` | HF weight progress, uvicorn banners, tracebacks |
| `*.log.1` | the previous run of each, kept for one generation |

Two behaviours worth knowing:

- **Stop with `.\install-server-task.ps1 -Stop`, not `Stop-ScheduledTask`.** Task Scheduler only
  terminates the process its action launched, so a bare stop leaves python orphaned and the port
  held; `-Stop` kills the server by command line and waits for the port to go quiet.
- **Re-run the installer if the runtime moves** — the task action stores the absolute path to
  `serve-hidden.ps1`. Moving the checkout, or switching to another venv, needs a fresh
  `.\install-server-task.ps1` (or `-Publish`, which no longer cares where the checkout lives).

### Notes and limits

- Capture goes through DirectShow, so it obeys **Settings → Privacy & security → Microphone → Let
  desktop apps access your microphone**. With that off you get digital silence.
- When a clip is silent (peak below −55 dB) the script says so instead of pretending it failed to
  hear words; check the hardware mute key and the privacy setting. If your microphone is simply
  quiet, `-Gain 10` (dB) lifts it before transcription.
- Text is inserted with `Ctrl+V`, so the target window must accept paste — the text is always on the
  clipboard if you prefer to paste yourself.
- Everything stays local: ffmpeg → `127.0.0.1` → Cohere model on your CPU. Nothing is uploaded.
- Measured on this machine: a 4–5 s clip transcribes in ~0.3 s, so the round trip feels immediate.
- `-Listen` registers Ctrl+Alt+Space; the script refuses to start if another program owns it.
- Each run prints `[copied to clipboard]` and, when paste is attempted,
  `[pasted with Ctrl+V into window 0x…]`. Clipboard-only output means the paste was skipped or the
  target refused `Ctrl+V`; run `.\dictate.ps1 -TestPaste` with the window focused, and if that types
  nothing the problem is the target app (some terminals need `Ctrl+Shift+V`, and elevated windows
  reject input from a non-elevated script).

## Gotchas

### Hugging Face symlinks and disk usage

The Hub cache uses symlinks. Without the *SeCreateSymbolicLink* privilege (enabled by **Settings →
Privacy & security → For developers → Developer Mode**, or by running elevated), `huggingface_hub`
falls back to copying blobs, which roughly **doubles** the on-disk footprint:

| Model | Download | Disk used, Developer Mode ON | Disk used, OFF |
|-------|----------|------------------------------|----------------|
| Nano (450M) | 0.9 GB | ~0.9 GB | ~1.8 GB |
| Full (2B) | 4.3 GB | ~4.3 GB | ~8.6 GB |

Either enable Developer Mode or budget for the mirror copy. `run-windows.ps1` sets
`HF_HUB_DISABLE_SYMLINKS_WARNING=1` to silence the (harmless) warning. Point the cache elsewhere with
`HF_HOME` if your system drive is tight.

### Long paths

Deeply nested cache paths plus 260-character limits can break extraction. Enable long paths once:

```powershell
Set-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem' LongPathsEnabled 1
```

(Run elevated; needs Windows 10 1607+.)

### Microsoft Defender

Real-time scanning slows model load noticeably (thousands of small files in `.venv` and the HF cache).
Optional exclusion, elevated:

```powershell
Add-MpPreference -ExclusionPath 'C:\path\to\cohere-transcribe-win'
```

Only do this for a directory you trust.

#### Defender ASR can block the voice helper

On a managed machine, attack-surface-reduction rule **"Use advanced protection against ransomware"**
(`C1DB55AB-C21A-4637-BB3F-A12568109D35`) intermittently refuses to launch a freshly built, unsigned
exe. That is not malware detection — it never appears in `Get-MpThreatDetection`; it shows up in the
`Microsoft-Windows-Windows Defender/Operational` log as event **1121** (blocked) with `Path` = the exe
and `Process Name` = the launcher.

This bites the Cohere voice helper specifically, because Copilot CLI launches it out of its own
package folder (`%LOCALAPPDATA%\copilot\pkg\win32-x64\<version>\prebuilds\win32-x64`), where the
transcript server's repo is *not* excluded. Symptom: `Voice engine error: Error: Voice connection
closed`, or `Access is denied` when starting the exe by hand. Rebuilding the shim changes its hash and
resets any accumulated reputation, so the block comes back.

`install-voice-shim.ps1` sidesteps the rule: it copies the exe to
`%LOCALAPPDATA%\Programs\cohere-transcribe-win\` and writes that **absolute path** into
`copilot-voice.path`. The CLI resolves the file with a path join, so an absolute value wins over the
package folder. Because the block is reputation-driven, the script then starts the installed copy once
with no config — the shim exits 2 immediately on a missing endpoint, so a clean 2 proves Windows let
the image load — and aborts instead of leaving `/voice` broken. Consequences:

- The install no longer depends on the clone: you can move or delete the repo, and a rebuild is
  picked up on the next install. The copy is only stale after you rebuild and do not re-run the
  installer.
- `-InRepo` keeps the exe in `copilot-voice-shim\out\` (in the repo, which is usually already
  excluded) and writes that path instead; `-CopyToPackage` restores the copy-next-to-the-helper
  layout, which is fine when that folder is excluded from ASR.
- If the launch test fails and you cannot rebuild inside an excluded folder, ask IT for either a
  Defender *exclusion* on `%LOCALAPPDATA%\copilot\pkg\win32-x64` or an ASR *exclusion* on the shim:

  ```powershell
  Add-MpPreference -AttackSurfaceReductionOnlyExclusions 'C:\path\to\cohere-voice-shim.exe'
  ```

  (elevated; group policy may re-apply and undo it)

Check what is blocking:

```powershell
Get-WinEvent -LogName 'Microsoft-Windows-Windows Defender/Operational' |
    Where-Object { $_.Id -in 1121, 1122 } | Select-Object -First 10 TimeCreated, Id, Message
```

### Firewall prompt

Binding to `0.0.0.0` (`-BindAddress 0.0.0.0`) triggers a Windows Defender Firewall prompt for
`python.exe`. Keep the default `127.0.0.1` if you do not need LAN access — it never prompts.

### Microphone access over the network

`navigator.mediaDevices` requires a secure context. `http://127.0.0.1` and `http://localhost` qualify;
`http://192.168.x.x:8777` does **not**, so live mode is unavailable on a plain LAN URL. Options:

- Run the browser on the same machine.
- Front it with HTTPS on the loopback address, e.g.
  `tailscale serve --bg --https=8777 http://127.0.0.1:8777`, then use the Tailscale HTTPS URL.
- Use a reverse proxy with a real certificate (Caddy, IIS, nginx).

### Live mode on CPU

Upstream assumes the model outruns realtime and re-runs inference on a fixed 0.3 s cadence. On CPU that
backlogs, so this port makes the partial-transcript interval adaptive:

```
partial_every = max(0.3 s, min(MAX_SEGMENT / 2, 2 × last_inference_seconds))
```

On fast hardware the behaviour is unchanged. On a CPU that needs 1 s per pass, partials arrive every
~2 s instead of piling up. Finals still fire on the VAD boundaries.

## Measured performance

This machine: Ryzen 7 PRO 8840HS (8C/16T, no CUDA), 32 GB RAM, Windows 11 26200, Python 3.14,
torch 2.15.0, float32.

Nano, `/transcribe`, `elapsed` as reported by the app (model inference only, excludes upload/decode):

| Clip | Threads | Inference | Realtime factor |
|------|---------|-----------|-----------------|
| 7.3 s | default (8) | 0.90 – 0.92 s | **8.0 – 8.1×** |
| 29.4 s | default (8) | 3.59 – 3.84 s | 7.7 – 8.2× |
| 7.3 s | `--threads 16` | 1.10 s | 6.7× |
| 29.4 s | `--threads 16` | 4.00 – 4.10 s | 7.2 – 7.3× |

Live mode with the same 7.3 s clip streamed over `/live`: 6 `partial` events and 1 `final`
containing the exact sentence (19 words with monotonic timestamps), `done` on stop.

Full 2B model (`--full`), same 5.76 s clip, `model=full`, both models resident:

| Model | Inference | Realtime factor | Text |
|-------|-----------|-----------------|------|
| `full` (2B) | 2.46 – 2.49 s | **2.3×** | exact sentence, 18 timestamped words |
| `nano` (450M) | 0.95 – 1.00 s | 5.8 – 6.0× | identical text |

Both models loaded together use ~10.2 GB working set (~15 GB private) and take about 10 s to
reach `ready` from a warm cache. Note nano is *slower* when the 2B model is also resident (5.8×
instead of 8×) — memory bandwidth, not threads. Only pass `--full` if you need the 2B model: it
roughly halves nano's throughput and adds a 4.3 GB download.

Two things worth knowing:

- **More threads is slower here.** 16 hyperthreads scored worse than torch's default 8 on this
  8C/16T Ryzen; SMT contention costs more than the extra parallelism gains. Leave `--threads`
  unset unless you are on a machine where measurements say otherwise.
- **Model load is not the bottleneck.** 937 weights load in about a second from a warm cache;
  the one-off cost is the 0.9 GB download (47 files, ~70 s on a 10 Mbit/s link).


Realistic expectation: **CPU-only Nano runs about 8× faster than realtime** on a current laptop CPU,
so `/transcribe` of short clips feels instant and live mode keeps up comfortably. The 2B model on CPU
is usable for file transcription and too slow for live use. A CUDA GPU changes both rows by an order
of magnitude.

## Troubleshooting

| Symptom | Fix |
|---------|-----|
| `--device cuda` exits immediately | No CUDA device/driver. Run `--device cpu`, or `nvidia-smi` to confirm the driver. The error is deliberate — it will not silently fall back. |
| `--device dml` prints a fallback message | Expected. DirectML is blocked by its torch 2.4.1 pin; see [above](#why-directml-is-blocked). |
| `FFmpegMissing` / 500 on upload | No ffmpeg anywhere: `pip install imageio-ffmpeg`, or install ffmpeg and reopen the terminal. `/info` shows what was resolved. |
| 400 `Unsupported language` | Only these are valid: `ar de el en es fr it ja ko nl pl pt vi zh`. |
| 400 `Audio is too short` / `No audio track` | The upload decoded to (almost) nothing. Verify with `ffmpeg -i file.ext` — video containers without audio, or a 0-byte file, hit this. |
| Page loads but the model picker is missing | Expected unless you passed `-Full`. |
| Status never leaves `downloading` | The prefetch did not complete. Re-run `.\setup-windows.ps1 -Full`, or `.\.venv\Scripts\python.exe server.py --download-only`. |
| Very slow first inference | Normal — the first pass pays for lazy weight materialisation and thread warm-up. Subsequent runs are steady-state. |
| `running scripts is disabled on this system` | `-ExecutionPolicy Bypass` as shown above, or `Unblock-File .\*.ps1`. |
| `[Errno 10048]` bind failure in `server.err.log`, or dictation hits a stale server | Two servers raced for the port. Stop with `.\install-server-task.ps1 -Stop` (not bare `Stop-ScheduledTask`, which orphans python) and start again; the launcher now refuses a second copy. |
| `Voice engine error: Error: Voice connection closed`, or `Access is denied` starting `cohere-voice-shim.exe` | Defender ASR rule `C1DB55AB-…` blocked the unsigned exe inside Copilot's package folder. Re-run `.\install-voice-shim.ps1` — it copies the helper to `%LOCALAPPDATA%\Programs\cohere-transcribe-win\` and launch-tests it there, and `-InRepo` points at the excluded checkout instead. If the self-test refuses the copy, exclude just that file (see "Defender ASR can block the voice helper"). |
| That error appears **together with the correct transcript** | Not Defender: the shim pushed an event on the heels of the `Finish` reply and the CLI dropped the pipe after inserting the text. Rebuild the shim (`dotnet publish …` in `copilot-voice-shim`); since `1.0.123` the helper deliberately sends no `sessionPreview` for this reason. |
| `/voice` suddenly offers to download `nemotron-…` / Foundry Local | Copilot CLI updated itself: the new version folder ships its own content-hashed helper and its own `copilot-voice.path`. Re-run `.\install-voice-shim.ps1` (it installs into the newest version) and restart the CLI. |
| Console window flashes on upload | Should not happen — decoding is spawned with `CREATE_NO_WINDOW` on Windows. Report it with the ffmpeg path from `/info`. |

## Uninstall

```powershell
.\install-server-task.ps1 -Uninstall   # stops the server and removes the logon task
deactivate            # if a venv is active
Remove-Item -Recurse -Force .venv
Remove-Item -Recurse -Force "$env:USERPROFILE\.cache\huggingface"   # only if unused by other tools
```

## Differences from upstream

- `server.py`: portable device resolution (`--device`, `--threads`), portable ffmpeg resolution
  (`--ffmpeg`, `%FFMPEG_BIN%`, PATH, bundled), `CREATE_NO_WINDOW` decoding, adaptive live partials,
  `--download-only`, and `/info` now reports the device label and ffmpeg path.
- Added `requirements-windows.txt`, `setup-windows.ps1`, `run-windows.ps1`, `serve-hidden.ps1`,
  `install-server-task.ps1`, `WINDOWS.md`.
- Docs: `README.md` gained a Windows section; the PyPI `transformers>=5.27` release is used instead of
  installing from GitHub `main`.
- `index.html` is untouched. The app is still one process, no build step, no database.
