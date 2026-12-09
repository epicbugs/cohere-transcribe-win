using System.Diagnostics;
using System.IO.Pipes;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace CohereVoiceShim;

/// <summary>
/// Protocol-compatible replacement for Copilot CLI's copilot-voice helper: serves the
/// JSON-RPC named pipe endpoint the CLI expects, captures the microphone itself, and
/// transcribes with a local cohere-transcribe-ui server instead of ONNX/Foundry Local.
/// </summary>
internal static class Program
{
    private const string VariantId = "cohere-transcribe-nano:cpu:1";
    private const string ConfigVar = "COPILOT_VOICE_SERVICE_CONFIG";

    private static readonly string LogPath = Path.Combine(
        Environment.GetEnvironmentVariable("COHERE_VOICE_SHIM_LOG_DIR")
            ?? Path.Combine(Path.GetTempPath(), "cohere-voice-shim"), "shim.log");

    private static readonly object ConnGate = new();
    private static readonly List<Conn> Conns = new();
    private static readonly HttpClient Http = new() { Timeout = TimeSpan.FromMinutes(5) };

    private static bool _enabled = true;
    private static string _selectedVariant = VariantId;

    // The CLI can boot with a Foundry model id persisted from earlier use. Only the Cohere
    // model is served, so a foreign id is logged and ignored rather than advertised.
    private static void NoteForeignVariant(string? requested)
    {
        if (!string.IsNullOrWhiteSpace(requested) && !string.Equals(requested.Trim(), VariantId, StringComparison.OrdinalIgnoreCase))
            Log($"ignoring model {requested}; serving {VariantId}");
    }
    private static string? _recordingStatus;
    private static string? _recordingId;
    private static Session? _session;

    private static string CohereUrl => (Environment.GetEnvironmentVariable("COHERE_TRANSCRIBE_URL")
        ?? "http://127.0.0.1:8777").TrimEnd('/');

    private static string ModelOverride => Environment.GetEnvironmentVariable("COHERE_VOICE_SHIM_MODEL") ?? "";
    private static string DeviceOverride => Environment.GetEnvironmentVariable("COHERE_VOICE_SHIM_DEVICE") ?? "";
    private static string TestWav => Environment.GetEnvironmentVariable("COHERE_VOICE_SHIM_WAV") ?? "";
    private static readonly string FfmpegPath = ResolveFfmpeg();

    private static void Log(string message)
    {
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(LogPath)!);
            lock (ConnGate) File.AppendAllText(LogPath, $"{DateTime.Now:HH:mm:ss.fff} {message}\n");
        }
        catch
        {
            // logging must never take the voice service down
        }
    }

    private static string ResolveFfmpeg()
    {
        var explicitPath = Environment.GetEnvironmentVariable("FFMPEG_BIN");
        if (!string.IsNullOrWhiteSpace(explicitPath) && File.Exists(explicitPath)) return explicitPath;
        return FindOnPath("ffmpeg.exe") ?? FindOnPath("ffmpeg") ?? "ffmpeg";
    }

    private static string? FindOnPath(string exe)
    {
        foreach (var dir in (Environment.GetEnvironmentVariable("PATH") ?? "").Split(Path.PathSeparator))
        {
            if (string.IsNullOrWhiteSpace(dir)) continue;
            try
            {
                var candidate = Path.Combine(dir.Trim('"'), exe);
                if (File.Exists(candidate)) return candidate;
            }
            catch
            {
                // malformed PATH entries are ignored
            }
        }
        return null;
    }

    private static string StripPipePrefix(string p) =>
        p.StartsWith(@"\\.\pipe\", StringComparison.OrdinalIgnoreCase) ? p[9..] : p;

    public static async Task<int> Main(string[] args)
    {
        try { File.Delete(LogPath); } catch { }

        var cfgRaw = Environment.GetEnvironmentVariable(ConfigVar) ?? "";
        Log($"start args=[{string.Join(' ', args)}] config={cfgRaw}");

        string? endpoint = null;
        try
        {
            var cfg = JsonNode.Parse(cfgRaw);
            endpoint = cfg?["endpoint"]?.GetValue<string>();
            var boot = cfg?["boot"];
            var bootEnabled = boot?["enabled"];
            // boot.enabled is the CLI's persisted *preference*, not a command to stop the engine.
            // Reporting false here makes the CLI conclude the service never came up and retry
            // until "voice service startup timed out", so the engine always reports itself ready.
            if (bootEnabled != null) Log($"boot preference enabled={bootEnabled.GetValueKind() == JsonValueKind.True}; engine reports enabled");
            var bootModel = boot?["selectedModel"]?.GetValue<string>();
            if (!string.IsNullOrWhiteSpace(bootModel)) NoteForeignVariant(bootModel);
        }
        catch (Exception e)
        {
            Log("config parse failed: " + e.Message);
        }

        if (endpoint == null)
        {
            Log("no endpoint in COPILOT_VOICE_SERVICE_CONFIG; nothing to serve");
            return 2;
        }

        var pipeName = StripPipePrefix(endpoint);
        Log($"serving pipe {pipeName}; cohere={CohereUrl}; model={(ModelOverride == "" ? "default" : ModelOverride)}; wav={(TestWav == "" ? "-" : TestWav)}; ffmpeg={FfmpegPath}");

        while (true)
        {
            var server = new NamedPipeServerStream(pipeName, PipeDirection.InOut,
                NamedPipeServerStream.MaxAllowedServerInstances, PipeTransmissionMode.Byte, PipeOptions.None);
            try
            {
                await server.WaitForConnectionAsync();
            }
            catch (Exception e)
            {
                Log("accept failed: " + e.Message);
                await Task.Delay(500);
                continue;
            }

            var conn = new Conn(server);
            lock (ConnGate) Conns.Add(conn);
            Log("client connected");
            _ = Task.Run(() => ServeAsync(conn));
        }
    }

    private static async Task ServeAsync(Conn conn)
    {
        try
        {
            while (true)
            {
                var frame = await conn.ReadFrameAsync();
                if (frame == null) break;
                // A malformed command body must not tear down the session: the CLI treats a
                // closed pipe as a transport failure and aborts the whole recording.
                try
                {
                    await HandleAsync(conn, frame);
                }
                catch (Exception e)
                {
                    Log($"command failed: {e.Message} ({Trunc(frame, 120)})");
                    try
                    {
                        if (JsonNode.Parse(frame)?["id"] is JsonValue idNode &&
                            idNode.GetValueKind() == JsonValueKind.Number)
                            Reply(conn, idNode.GetValue<long>(), "Unit");
                    }
                    catch { }
                }
            }
        }
        catch (Exception e)
        {
            Log("serve loop ended: " + e.Message);
        }
        finally
        {
            lock (ConnGate) Conns.Remove(conn);
            conn.Dispose();
            Log("client disconnected");
        }
    }

    private static async Task HandleAsync(Conn conn, string json)
    {
        JsonNode? node;
        try { node = JsonNode.Parse(json); }
        catch { Log("bad frame: " + Trunc(json)); return; }
        if (node == null) return;

        var id = node["id"]?.GetValue<long>() ?? 0;
        var command = node["command"];
        if (command == null) { Log("frame without command: " + Trunc(json)); return; }

        string name;
        JsonNode? body = null;
        if (command.GetValueKind() == JsonValueKind.String)
        {
            name = command.GetValue<string>();
        }
        else
        {
            var first = command.AsObject().First();
            name = first.Key;
            body = first.Value;
        }

        Log($"cmd #{id} {name} {Trunc(body?.ToJsonString() ?? "")}");

        switch (name)
        {
            case "Connect":
                var connectEnabled = body?["enabled"];
                if (connectEnabled != null) Log($"Connect preference enabled={connectEnabled.GetValueKind() == JsonValueKind.True}; engine reports enabled");
                var selected = body?["selectedModel"]?.GetValue<string>();
                if (!string.IsNullOrWhiteSpace(selected)) NoteForeignVariant(selected);
                // The helper serialises its reply enum externally tagged: {"Snapshot": {...}}.
                Reply(conn, id, new JsonObject { ["Snapshot"] = Snapshot() });
                break;

            case "SetEnabled":
            case "SetEnabledAndSave":
            case "SaveEnabledIfReady":
                var enabledNode = body?["enabled"];
                if (enabledNode != null) _enabled = enabledNode.GetValueKind() == JsonValueKind.True;
                Reply(conn, id, "Unit");
                BroadcastState();
                break;

            case "SelectModel":
            case "SelectModelAndSave":
                NoteForeignVariant(body?.GetValue<string>());
                Reply(conn, id, "Unit");
                BroadcastState();
                break;

            case "Open":
                var openId = ReadRecordingId(body);
                Reply(conn, id, "Unit");
                await StartSessionAsync(openId);
                break;

            case "Finish":
                var finishId = ReadRecordingId(body);
                var commit = body is JsonObject finishBody
                    && finishBody["commit"]?.GetValueKind() == JsonValueKind.True;
                // Only the Finish reply carries a payload the CLI reads back as the
                // transcript, and it too is externally tagged: {"Finished": {...}}.
                JsonNode finished;
                _deferEvents = true;
                try { finished = await FinishSessionAsync(finishId, commit); }
                finally { _deferEvents = false; }
                Reply(conn, id, new JsonObject { ["Finished"] = finished });
                FlushDeferredEvents();
                break;

            default:
                // RefreshCatalog / ListDevices / DownloadModel / CancelDownloadAndSave /
                // DeleteModelAndSave / InstallRuntime / SelectAudioDeviceAndSave /
                // AcknowledgeOperationError need no real work against a local server.
                Reply(conn, id, "Unit");
                BroadcastState();
                break;
        }
    }

    private static async Task StartSessionAsync(string sessionId)
    {
        // The CLI's Open may arrive without an identifier; mint one so the session is
        // still addressable and Finish has something to match against.
        if (string.IsNullOrEmpty(sessionId)) sessionId = Guid.NewGuid().ToString("N");
        if (_session != null) Log($"replacing stale session {_session.Id}");

        var session = new Session(sessionId);
        _session = session;
        _recordingId = sessionId;
        _recordingStatus = "opening";
        BroadcastState();

        try
        {
            await session.StartAsync();
            _recordingStatus = "active";
            BroadcastState();
            Log($"session {sessionId} recording ({(TestWav == "" ? "microphone" : "wav " + TestWav)})");
        }
        catch (Exception e)
        {
            Log("capture failed: " + e.Message);
            _recordingStatus = null;
            _recordingId = null;
            _session = null;
            BroadcastState();
            BroadcastEvent(new JsonObject
            {
                ["type"] = "micError",
                ["sessionId"] = sessionId,
                ["subreason"] = "device-unavailable",
            });
        }
    }

    private static async Task<JsonNode> FinishSessionAsync(string sessionId, bool commit)
    {
        var session = _session;
        if (session == null)
        {
            _recordingStatus = null;
            _recordingId = null;
            BroadcastState();
            return Result("lost", reason: "unknown-session");
        }

        // One recording at a time, so an identifier that does not match is a naming
        // difference rather than a different session. Discarding would lose the
        // utterance, so note it and finish the recording we actually have.
        if (sessionId != "" && session.Id != sessionId)
            Log($"Finish id {sessionId} != open id {session.Id}; finishing the active session");

        _session = null;
        byte[] pcm;
        try
        {
            pcm = await session.StopAsync();
        }
        catch (Exception e)
        {
            Log("stop failed: " + e.Message);
            pcm = Array.Empty<byte>();
        }
        _recordingStatus = null;
        _recordingId = null;
        BroadcastState();

        if (!commit) return Result("discarded");
        if (pcm.Length < 1600)
        {
            Log($"session {sessionId}: only {pcm.Length} bytes of audio");
            return Result("lost", reason: "stt-error");
        }

        Log($"session {sessionId}: {pcm.Length / 32000.0:F2}s captured, posting to {CohereUrl}/transcribe");
        try
        {
            var text = await TranscribeAsync(pcm);
            Log($"session {sessionId}: transcript \"{text}\"");
            BroadcastEvent(new JsonObject
            {
                ["type"] = "sessionPreview",
                ["sessionId"] = sessionId,
                ["partialTranscript"] = text,
            });
            return Result("committed", text: text);
        }
        catch (Exception e)
        {
            Log("transcribe failed: " + e.Message);
            BroadcastEvent(new JsonObject
            {
                ["type"] = "sttError",
                ["sessionId"] = sessionId,
                ["subreason"] = "transcription-failed",
            });
            return Result("lost", reason: "stt-error");
        }
    }

    private static async Task<string> TranscribeAsync(byte[] pcm)
    {
        var wav = WrapWav(pcm, 16000, 1);
        using var form = new MultipartFormDataContent();
        var file = new ByteArrayContent(wav);
        file.Headers.ContentType = new MediaTypeHeaderValue("audio/wav");
        form.Add(file, "audio", "clip.wav");
        if (ModelOverride != "") form.Add(new StringContent(ModelOverride), "model");

        using var response = await Http.PostAsync(CohereUrl + "/transcribe", form);
        var payload = await response.Content.ReadAsStringAsync();
        if (!response.IsSuccessStatusCode)
            throw new HttpRequestException($"{(int)response.StatusCode} {payload}");

        var json = JsonNode.Parse(payload);
        return (json?["text"]?.GetValue<string>() ?? "").Trim();
    }

    private static byte[] WrapWav(byte[] pcm, int rate, int channels)
    {
        var buffer = new byte[44 + pcm.Length];
        void Ascii(int offset, string s) => Encoding.ASCII.GetBytes(s).CopyTo(buffer, offset);

        Ascii(0, "RIFF");
        BitConverter.TryWriteBytes(buffer.AsSpan(4, 4), 36 + pcm.Length);
        Ascii(8, "WAVEfmt ");
        BitConverter.TryWriteBytes(buffer.AsSpan(16, 4), 16);
        BitConverter.TryWriteBytes(buffer.AsSpan(20, 2), (short)1);
        BitConverter.TryWriteBytes(buffer.AsSpan(22, 2), (short)channels);
        BitConverter.TryWriteBytes(buffer.AsSpan(24, 4), rate);
        BitConverter.TryWriteBytes(buffer.AsSpan(28, 4), rate * channels * 2);
        BitConverter.TryWriteBytes(buffer.AsSpan(32, 2), (short)(channels * 2));
        BitConverter.TryWriteBytes(buffer.AsSpan(34, 2), (short)16);
        Ascii(36, "data");
        BitConverter.TryWriteBytes(buffer.AsSpan(40, 4), pcm.Length);
        Buffer.BlockCopy(pcm, 0, buffer, 44, pcm.Length);
        return buffer;
    }

    private static JsonObject Result(string kind, string? text = null, string? reason = null)
    {
        var obj = new JsonObject { ["kind"] = kind };
        if (text != null) obj["text"] = text;
        if (reason != null) obj["reason"] = reason;
        return obj;
    }

    private static JsonObject Snapshot()
    {
        var models = new JsonArray
        {
            new JsonObject
            {
                ["variantId"] = _selectedVariant,
                ["displayName"] = "cohere-transcribe-nano",
                ["alias"] = "cohere-transcribe-nano",
                ["sizeBytes"] = 0,
                ["device"] = "CPU",
                ["cached"] = true,
                ["inCatalog"] = true,
            },
        };

        return new JsonObject
        {
            // VoiceState::Ready carries the variantId of the loaded model; the CLI's client
            // rejects the whole snapshot ("Voice connection closed", then a reconnect storm)
            // if a ready state arrives without one.
            ["state"] = new JsonObject { ["kind"] = "ready", ["variantId"] = _selectedVariant },
            ["enabled"] = _enabled,
            ["selectedTarget"] = _selectedVariant,
            ["models"] = models,
            ["catalogStatus"] = "ok",
            ["inFlightDownloads"] = new JsonArray(),
            ["recording"] = _recordingStatus == null
                ? null
                : new JsonObject { ["recordingId"] = _recordingId, ["status"] = _recordingStatus },
            ["lastOperationError"] = null,
            ["selectedDevice"] = null,
        };
    }

    private static void Reply(Conn conn, long id, JsonNode value) =>
        Send(conn, new JsonObject { ["Reply"] = new JsonArray { id, value } });

    // Open/Finish carry the identifier bare on the wire ("Open":"<id>"); Finish adds a
    // commit flag and may carry it as a field. Keep the older spellings working too.
    private static string ReadRecordingId(JsonNode? body)
    {
        if (body is JsonValue bare && bare.GetValueKind() == JsonValueKind.String)
            return bare.GetValue<string>() ?? "";
        if (body is not JsonObject obj) return "";
        foreach (var key in new[] { "recording_id", "recordingId", "sessionId" })
        {
            if (obj[key] is JsonValue value && value.GetValueKind() == JsonValueKind.String)
                return value.GetValue<string>() ?? "";
        }
        return "";
    }

    // An unsolicited Event frame that lands between a request and its Reply breaks the
    // client's request matching; it closes the pipe and the utterance is lost. While a
    // slow command (Finish, which waits for the transcript) is outstanding, hold events
    // back and flush them once its Reply is on the wire.
    private static bool _deferEvents;
    private static readonly List<JsonNode> DeferredEvents = new();
    private static bool _deferredState;

    private static void BroadcastState()
    {
        if (_deferEvents) { _deferredState = true; return; }
        var payload = new JsonObject
        {
            ["Event"] = new JsonObject { ["type"] = "state", ["snapshot"] = Snapshot() },
        };
        Conn[] targets;
        lock (ConnGate) targets = Conns.ToArray();
        foreach (var conn in targets) Send(conn, payload);
    }

    private static void BroadcastEvent(JsonObject inner)
    {
        if (_deferEvents) { DeferredEvents.Add(inner.DeepClone()); return; }
        var payload = new JsonObject { ["Event"] = inner };
        Conn[] targets;
        lock (ConnGate) targets = Conns.ToArray();
        foreach (var conn in targets) Send(conn, payload);
    }

    private static void FlushDeferredEvents()
    {
        var events = DeferredEvents.ToArray();
        DeferredEvents.Clear();
        var state = _deferredState;
        _deferredState = false;
        foreach (var inner in events) BroadcastEvent(inner.AsObject());
        if (state) BroadcastState();
    }

    private static void Send(Conn conn, JsonNode payload)
    {
        try { conn.Send(payload.ToJsonString()); }
        catch (Exception e) { Log("send failed: " + e.Message); }
    }

    private static string Trunc(string s, int max = 200) => s.Length <= max ? s : s[..max] + "...";

    private sealed class Conn : IDisposable
    {
        private readonly NamedPipeServerStream _pipe;
        private readonly object _writeLock = new();

        public Conn(NamedPipeServerStream pipe) => _pipe = pipe;

        public async Task<string?> ReadFrameAsync()
        {
            var header = new byte[4];
            if (!await ReadExactAsync(header)) return null;
            var length = BitConverter.ToInt32(header, 0);
            if (length <= 0 || length > 64 * 1024 * 1024) return null;
            var body = new byte[length];
            if (!await ReadExactAsync(body)) return null;
            return Encoding.UTF8.GetString(body);
        }

        private async Task<bool> ReadExactAsync(byte[] buffer)
        {
            var offset = 0;
            while (offset < buffer.Length)
            {
                var read = await _pipe.ReadAsync(buffer.AsMemory(offset));
                if (read <= 0) return false;
                offset += read;
            }
            return true;
        }

        public void Send(string json)
        {
            var body = Encoding.UTF8.GetBytes(json);
            var frame = new byte[4 + body.Length];
            BitConverter.TryWriteBytes(frame.AsSpan(0, 4), body.Length);
            body.CopyTo(frame, 4);
            lock (_writeLock)
            {
                var sw = System.Diagnostics.Stopwatch.StartNew();
                _pipe.Write(frame, 0, frame.Length);
                _pipe.Flush();
                // A write only completes once the peer has a read pending; if that never
                // happens the CLI has gone away, so surface it instead of blocking forever.
                if (sw.ElapsedMilliseconds > 2000)
                    Log($"slow send {frame.Length}b took {sw.ElapsedMilliseconds}ms");
            }
        }

        public void Dispose()
        {
            try { _pipe.Dispose(); } catch { }
        }
    }

    private sealed class Session
    {
        private readonly MemoryStream _pcm = new();
        private readonly CancellationTokenSource _cts = new();
        private Process? _ffmpeg;
        private Task? _pump;

        public Session(string id) => Id = id;

        public string Id { get; }

        public async Task StartAsync()
        {
            if (!string.IsNullOrEmpty(TestWav))
            {
                var bytes = await File.ReadAllBytesAsync(TestWav);
                var pcm = ExtractPcm(bytes);
                await _pcm.WriteAsync(pcm);
                Log($"loaded {pcm.Length} bytes from {TestWav}");
                return;
            }

            var device = string.IsNullOrEmpty(DeviceOverride) ? await ResolveDeviceAsync() : DeviceOverride;
            var psi = new ProcessStartInfo(FfmpegPath)
            {
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                UseShellExecute = false,
                CreateNoWindow = true,
            };
            foreach (var a in new[]
                     {
                         "-hide_banner", "-loglevel", "error", "-f", "dshow",
                         "-audio_buffer_size", "50", "-i", $"audio={device}",
                         "-ac", "1", "-ar", "16000", "-f", "s16le", "-",
                     })
            {
                psi.ArgumentList.Add(a);
            }

            _ffmpeg = Process.Start(psi) ?? throw new InvalidOperationException("ffmpeg did not start");
            var process = _ffmpeg;
            _ = Task.Run(async () =>
            {
                try
                {
                    string? line;
                    while ((line = await process.StandardError.ReadLineAsync()) != null) Log("ffmpeg: " + line);
                }
                catch { }
            });
            _pump = Task.Run(async () =>
            {
                var buffer = new byte[32000];
                try
                {
                    int read;
                    while ((read = await process.StandardOutput.BaseStream.ReadAsync(buffer, _cts.Token)) > 0)
                    {
                        lock (_pcm) _pcm.Write(buffer, 0, read);
                    }
                }
                catch (OperationCanceledException) { }
                catch (Exception e) { Log("pump ended: " + e.Message); }
            });
            Log($"ffmpeg capture started for {Id} on device \"{device}\"");
        }

        public async Task<byte[]> StopAsync()
        {
            if (!string.IsNullOrEmpty(TestWav))
            {
                lock (_pcm) return _pcm.ToArray();
            }

            // Closing ffmpeg's stdout lets the pump drain whatever is still buffered
            // instead of cancelling the read and dropping the tail of the recording.
            try { _ffmpeg?.Kill(true); } catch { }
            try
            {
                if (_pump != null) await Task.WhenAny(_pump, Task.Delay(2000));
            }
            catch { }
            try { _cts.Cancel(); } catch { }

            lock (_pcm) return _pcm.ToArray();
        }

        private static async Task<string> ResolveDeviceAsync()
        {
            var psi = new ProcessStartInfo(FfmpegPath)
            {
                RedirectStandardError = true,
                RedirectStandardOutput = true,
                UseShellExecute = false,
                CreateNoWindow = true,
            };
            foreach (var a in new[] { "-hide_banner", "-list_devices", "true", "-f", "dshow", "-i", "dummy" })
                psi.ArgumentList.Add(a);

            using var process = Process.Start(psi) ?? throw new InvalidOperationException("ffmpeg did not start");
            var stderr = await process.StandardError.ReadToEndAsync();
            await process.WaitForExitAsync();

            var match = System.Text.RegularExpressions.Regex.Match(stderr, "\"([^\"]+)\"\\s*\\(audio\\)");
            if (!match.Success) throw new InvalidOperationException("no DirectShow audio input device found");
            return match.Groups[1].Value;
        }

        private static byte[] ExtractPcm(byte[] wav)
        {
            if (wav.Length <= 44 || Encoding.ASCII.GetString(wav, 0, 4) != "RIFF") return wav;
            var offset = 12;
            while (offset + 8 <= wav.Length)
            {
                var chunkId = Encoding.ASCII.GetString(wav, offset, 4);
                var size = BitConverter.ToInt32(wav, offset + 4);
                if (chunkId == "data")
                {
                    var start = offset + 8;
                    var length = Math.Min(size, wav.Length - start);
                    return wav.AsSpan(start, length).ToArray();
                }
                offset += 8 + size + (size % 2);
            }
            return wav[44..];
        }
    }
}


