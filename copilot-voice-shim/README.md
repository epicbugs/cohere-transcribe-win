# cohere-voice-shim

Makes Copilot CLI's built-in **`/voice`** mode transcribe with the local
[`cohere-transcribe-ui`](../README.md) server instead of Foundry Local.

Copilot CLI does not have a setting for a custom speech-to-text endpoint. It spawns a helper
executable, talks to it over a named pipe in JSON, and that helper is a Foundry Local model runner.
This project is a drop-in replacement executable that speaks the same protocol but sends the audio
to `http://127.0.0.1:8777/transcribe` instead.

Nothing in Copilot is patched: the CLI reads the helper's filename from a one-line file called
`copilot-voice.path`, so installing means pointing that file at `cohere-voice-shim.exe`.

## Requirements

| | |
|---|---|
| Copilot CLI | 1.0.122 (the protocol is unversioned; see [Limitations](#limitations)) |
| .NET SDK | 11 or newer, to build (the published exe is framework-dependent) |
| ffmpeg | on `PATH`, for microphone capture (`winget install Gyan.FFmpeg`) |
| Cohere server | running locally — `..\run-windows.ps1`, or `.venv\Scripts\python.exe ..\server.py` |

## Build and test

```powershell
cd copilot-voice-shim
dotnet publish -c Release -r win-x64 --self-contained false -p:PublishSingleFile=true -o out
```

`test-shim.ps1` exercises the whole path without touching the Copilot install: it synthesises a WAV
with SAPI, starts the shim against a throwaway pipe, and drives it with `test-client`, which speaks
the same protocol the CLI does.

```powershell
.\test-shim.ps1                      # synthesised speech, asserts on the transcript
.\test-shim.ps1 -Mic -RecordSeconds 6  # real microphone, prints whatever it hears
```

Expected tail of a passing run:

```
PASS result.kind is committed
TRANSCRIPT: The quick brown fox jumps over the lazy dog near the riverbank.
0 failure(s)
```

## Install

```powershell
.\install-voice-shim.ps1            # add -DryRun to see the plan, -SkipSettings to leave settings.json alone
```

The script finds every Copilot CLI version that has a voice helper (newest wins), backs the original
filename up to `copilot-voice.path.stock`, points `copilot-voice.path` at the shim, and sets
`voice.enabled = true` in `~/.copilot/settings.json` (backing it up to `settings.json.bak-voice-shim`).
Re-running it refreshes the install and is otherwise a no-op.

The exe is copied to a normal per-user install directory —
`%LOCALAPPDATA%\Programs\cohere-transcribe-win\cohere-voice-shim.exe` — and the pointer holds that
absolute path. That keeps working after you delete or move the clone, and it survives a rebuild
without a re-install. (The transcribe server is a separate matter — see `install-server-task.ps1
-Publish` in [`WINDOWS.md`](../WINDOWS.md#keep-the-server-running) if you want the checkout to be
disposable too.) After copying, the script starts the installed exe once with no config: the shim
exits immediately with code 2 on a missing endpoint, so a clean 2 means Windows let the image load,
which is exactly what Defender's ASR rules can refuse. If that launch test fails the script stops and
prints the one-line fix instead of leaving `/voice` broken.

The CLI resolves the pointer with a path join, so any absolute value wins over the package folder.
That matters because ASR rule "Use advanced protection against ransomware"
(`C1DB55AB-C21A-4637-BB3F-A12568109D35`) intermittently refuses to launch a freshly built unsigned exe
from `%LOCALAPPDATA%\copilot\pkg\...`, and the CLI then reports `Voice connection closed`.

Two other placements, for the cases the default does not cover:

| Flag | Where the exe lives | Use when |
|------|--------------------|----------|
| `-InRepo` | stays in `.\out`, no copy | the repo is already ASR-excluded and you want the rebuilt exe picked up in place |
| `-InstallDir D:\tools\cohere-voice` | your choice | `%LOCALAPPDATA%` is not where you keep tools |
| `-CopyToPackage` | inside Copilot's package folder | that folder is ASR-excluded; this is what a stock helper looks like |

Switching modes deletes the previous mode's copy, since an unused unsigned exe sitting around keeps
triggering Defender scans. A copy the CLI is still running cannot be deleted — Windows holds the image
open — so the script warns and leaves it in place instead of failing; the pointer is updated either
way, and the next install removes it.

Then restart Copilot CLI and press **Ctrl+Space**, or run `/voice on`. The shim logs to
`%TEMP%\cohere-voice-shim\shim.log` — that file is the first place to look when something is wrong.

## Uninstall

```powershell
.\uninstall-voice-shim.ps1          # add -DryRun to see the plan, -KeepSettings to keep voice enabled
```

Restores `copilot-voice.path` from `.stock`, deletes the shim and its marker, and puts
`settings.json` back from its backup. Because the settings file is restored wholesale, edits made to
it since installing are lost — pass `-KeepSettings` if that matters.

## How it works

Copilot starts the helper with **no arguments**, working directory `prebuilds\win32-x64`, and one
environment variable:

```jsonc
// COPILOT_VOICE_SERVICE_CONFIG
{
  "home": "C:\\Users\\you\\.copilot",
  "cache": "C:\\Users\\you\\AppData\\Local\\copilot",
  "endpoint": "\\\\.\\pipe\\copilot-voice-<random>",   // the pipe the helper must serve
  "boot": { "enabled": true, "selectedModel": null, "selectedDevice": null }
}
```

Frames on that pipe are a 4-byte little-endian length followed by UTF-8 JSON. Commands arrive as
`{"id": <n>, "command": {"<Name>": <body>}}` and are answered with the `id` they carried.

Replies are a two-element tuple — the externally tagged form of the Rust enum the real helper
serialises — where `["Unit"]`-style variants are the bare string:

```jsonc
{"Reply": [1, {"Snapshot": { /* state */ }}]}
{"Reply": [2, "Unit"]}
{"Reply": [5, {"Finished": {"kind": "committed", "text": "hello there"}}]}
```

Every payload variant is tagged, including `Finish`; an untagged `{kind, text}` fails to deserialize
in the helper and tears the connection down.

Events are pushed unsolicited, the useful one being:

```jsonc
{"Event": {"type": "state", "snapshot": { /* state */ }}}
```

The helper also defines `sessionPreview` (`sessionId`, `partialTranscript`), `sessionAudio`, `micError`,
`sttError` and `operationError`; the shim only emits `micError`, and only when capture fails — see the
note on `Finish` below for why it emits nothing else.

`Finish` replies with `{"Finished": {…}}`; `kind` is `committed`, `discarded` or `lost`, and `lost`
carries a `reason` of `not-ready`, `mic-error`, `stt-error`, `engine-disabled` or `unknown-session`.
The value resolved by `Open` is ignored by the CLI.

The reply to `Finish` is the only thing that can carry the transcript back, and the helper waits for
it: measured latency tolerance is at least 3 s, so a one-second CPU transcription is comfortable.
Nothing may be pushed while that reply is outstanding — a stray `Event` between request and reply
breaks the helper's request matching, it closes the pipe and the utterance is lost. The shim
therefore holds events during `Finish` and flushes them immediately after the reply.

Nothing may be pushed *just after* that reply either. An `Event` on its heels races whatever request
the CLI sends next, and 1.0.123 reacts by dropping the pipe: the text still arrives (it came in the
reply) but the CLI paints `Voice engine error: Error: Voice connection closed` over it and the voice
engine stays dead until it is re-armed. This is why the shim sends **no** `sessionPreview`/`sttError`
event — the state snapshot is the only thing flushed after a `Finish` reply.

`Open` sends the identifier as a bare JSON string (`{"Open": "e2e-1"}`) while `Finish` sends an
object (`{"Finish": {"recording_id": "e2e-1", "commit": true}}`); the shim accepts a bare string or
`recording_id`/`recordingId`/`sessionId` on `Open`, and mints an identifier when none arrives.
Because only one recording exists at a time, a `Finish` whose identifier does not match the open one
finishes the active session rather than discarding the audio. While recording, the snapshot's
`recording` carries `{"recordingId": "...", "status": "opening" | "active"}` and is `null` otherwise,
matching the `VoiceRecording` shape the CLI expects.

Commands the shim implements for real: `Connect`, `SetEnabled` (and its `…AndSave` aliases), `Open`,
`Finish`. Everything else — `RefreshCatalog`, `SelectModel`, `ListDevices`, `DownloadModel`,
`CancelDownloadAndSave`, `DeleteModelAndSave`, `InstallRuntime`, `SelectAudioDeviceAndSave`,
`AcknowledgeOperationError` — answers `"Unit"` and re-broadcasts state, because a local HTTP server
has nothing to download, install or enumerate.

The snapshot it reports advertises exactly one model, so the CLI's model picker has a single choice:

```jsonc
{
  "state": { "kind": "ready", "variantId": "cohere-transcribe-nano:cpu:1" },
  "enabled": true,
  "selectedTarget": "cohere-transcribe-nano:cpu:1",
  "models": [{ "variantId": "cohere-transcribe-nano:cpu:1", "displayName": "cohere-transcribe-nano",
               "device": "CPU", "cached": true, "inCatalog": true, "sizeBytes": 0 }],
  "catalogStatus": "ok",
  "inFlightDownloads": [], "recording": null,
  "lastOperationError": null, "selectedDevice": null
}
```

`state.variantId` is mandatory on a `ready` state: without it the helper cannot deserialize the
`Connect` reply, closes the pipe and retries every ~62 ms until it reports
`voice service startup timed out`. `models[].sizeBytes` and a `catalogStatus` are required for the
same reason.

Capturing audio: on `Open` the shim spawns
`ffmpeg -f dshow -audio_buffer_size 50 -i audio=<device> -ac 1 -ar 16000 -f s16le -` and keeps the
PCM. The device comes from `COHERE_VOICE_SHIM_DEVICE` or, when unset, the first `(audio)` device in
`ffmpeg -list_devices true`. On `Finish` the buffer is posted to `/transcribe` as 16 kHz mono WAV and
the reply becomes the `Finish` result. Expect roughly a second of lead-in before the first sample
arrives from DirectShow.

## Configuration

| Variable | Effect |
|---|---|
| `COHERE_TRANSCRIBE_URL` | server base URL (default `http://127.0.0.1:8777`) |
| `COHERE_VOICE_SHIM_MODEL` | model key passed to the server (default: the server's default) |
| `COHERE_VOICE_SHIM_DEVICE` | DirectShow capture device name, overriding auto-detection |
| `COHERE_VOICE_SHIM_WAV` | skip the microphone and replay a WAV file — used by `test-shim.ps1` |
| `COHERE_VOICE_SHIM_LOG_DIR` | where `shim.log` goes (default `%TEMP%\cohere-voice-shim`) |

## Limitations

- **Version-locked by nature.** The wire format is an internal protocol. A Copilot CLI update may
  change it, and the helper is only present in some builds (`1.0.122` has one; several older
  versions on this machine do not). **Every CLI update also renames the stock helper** — 1.0.123
  ships `copilot-voice.cf4d92ff59ee4246abf443e50af46035.exe`, so the new version folder has its own
  `copilot-voice.path` and voice silently falls back to Foundry Local (it will offer to download
  `nemotron-…`) until you re-run `install-voice-shim.ps1`. If `/voice` stops working after an
  upgrade, check `prebuilds\win32-x64` and re-run the install.
- **One model, CPU only.** The catalog exists to satisfy the CLI; it is not a real device/model
  matrix.
- **No streaming.** The shim emits no `sessionPreview`, so the CLI cannot show words as you speak:
  the transcript arrives in one piece when you release the key. Sending a preview used to break the
  connection (see the `Finish` note above), and the whole clip goes to the server in one request
  anyway.
- **~1 s capture lead-in** from DirectShow startup, so very short utterances may arrive empty.
- **The pipe needs a reader.** A write to a named pipe only completes once the peer has a read
  pending. The real CLI always keeps one outstanding; the bundled `test-client` does the same, and
  the shim logs `slow send` if a write takes over two seconds.
