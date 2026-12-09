using System.Collections.Concurrent;
using System.IO.Pipes;
using System.Text;
using System.Text.Json;

// Plays the part of the CLI's native voice client against cohere-voice-shim:
// same length-prefixed JSON framing, same command order, real assertions.
//
// A background reader is always pending, exactly like the CLI's client, which
// dispatches events (state, modelDownloadProgress, sessionPreview, ...) while it
// can also write. Without it the shim's sends and this client's writes deadlock.

string pipeName = "";
string expect = "";
var recordSeconds = 0.5;
for (var i = 0; i < args.Length; i++)
{
    switch (args[i])
    {
        case "--pipe" when i + 1 < args.Length:
            pipeName = args[++i];
            break;
        case "--expect" when i + 1 < args.Length:
            expect = args[++i];
            break;
        case "--record-seconds" when i + 1 < args.Length:
            recordSeconds = double.Parse(args[++i], System.Globalization.CultureInfo.InvariantCulture);
            break;
        case "-h":
        case "--help":
            Console.WriteLine("usage: cohere-voice-test-client --pipe <name> [--expect <text>] [--record-seconds <n>]");
            return 0;
    }
}

if (string.IsNullOrEmpty(pipeName))
{
    Console.Error.WriteLine("--pipe is required");
    return 2;
}

var failures = new List<string>();

void Check(string label, bool ok, string? detail = null)
{
    if (ok)
    {
        Console.WriteLine($"PASS {label}");
        return;
    }

    Console.WriteLine($"FAIL {label} :: {detail}");
    failures.Add(label);
}

using var deadline = new CancellationTokenSource(TimeSpan.FromMinutes(3));
var token = deadline.Token;
await using var client = new NamedPipeClientStream(".", pipeName, PipeDirection.InOut, PipeOptions.Asynchronous);
await client.ConnectAsync(15000, token);
Console.WriteLine($"connected to {pipeName}");

var pending = new ConcurrentDictionary<int, TaskCompletionSource<JsonElement>>();
var events = new System.Collections.Concurrent.ConcurrentBag<JsonElement>();
_ = Task.Run(async () =>
{
    var header = new byte[4];
    while (!token.IsCancellationRequested)
    {
        if (!await ReadExactAsync(client, header, token)) return;
        var length = BitConverter.ToInt32(header, 0);
        if (length <= 0 || length > 64 * 1024 * 1024) return;
        var body = new byte[length];
        if (!await ReadExactAsync(client, body, token)) return;

        var json = Encoding.UTF8.GetString(body);
        Console.WriteLine($"<- {json}");
        JsonElement message;
        using (var document = JsonDocument.Parse(json)) message = document.RootElement.Clone();

        if (message.TryGetProperty("Event", out var evt)) events.Add(evt);

        if (message.TryGetProperty("Reply", out var reply)
            && reply.ValueKind == JsonValueKind.Array
            && reply.GetArrayLength() == 2
            && reply[0].TryGetInt32(out var replyId)
            && pending.TryRemove(replyId, out var completion))
        {
            completion.TrySetResult(reply[1]);
        }
    }
});

async Task SendAsync(string json)
{
    var body = Encoding.UTF8.GetBytes(json);
    var frame = new byte[4 + body.Length];
    BitConverter.TryWriteBytes(frame.AsSpan(0, 4), body.Length);
    body.CopyTo(frame, 4);
    await client.WriteAsync(frame, token);
    await client.FlushAsync(token);
    Console.WriteLine($"-> {json}");
}

async Task<JsonElement?> CallAsync(int id, string command)
{
    var completion = new TaskCompletionSource<JsonElement>(TaskCreationOptions.RunContinuationsAsynchronously);
    pending[id] = completion;
    await SendAsync($$"""{"id":{{id}},"command":{{command}}}""");
    try
    {
        return await completion.Task.WaitAsync(TimeSpan.FromSeconds(150), token);
    }
    catch (TimeoutException)
    {
        return null;
    }
}

string? ReplyString(JsonElement? reply) =>
    reply is { ValueKind: JsonValueKind.String } ? reply.Value.GetString() : null;

// The CLI always boots with the persisted preference, which is false until voice is turned on.
// Reporting that through made the CLI decide the service never started and retry until timeout.
var connect = await CallAsync(1, """{"Connect":{"enabled":false,"selectedModel":null,"selectedDevice":null}}""");
var snapshot = connect is { ValueKind: JsonValueKind.Object } c
    && c.TryGetProperty("Snapshot", out var s) && s.ValueKind == JsonValueKind.Object
        ? s
        : (JsonElement?)null;
Check("Connect replies with {Snapshot: ...}", snapshot is not null, connect?.ToString() ?? "(no reply)");
Check("Connect with enabled:false still reports an enabled engine", snapshot is { } se && se.TryGetProperty("enabled", out var sev) && sev.ValueKind == JsonValueKind.True, snapshot?.ToString() ?? "(no snapshot)");
var stateKind = snapshot is not null
    && snapshot.Value.TryGetProperty("state", out var state)
    && state.TryGetProperty("kind", out var kindElement)
        ? kindElement.GetString()
        : null;
Check("state.kind is ready", stateKind == "ready", stateKind ?? "(missing)");
// Ready without variantId makes the Rust client fail to deserialize the Connect reply, so it
// closes the pipe and retries every ~62 ms until "voice service startup timed out".
string? variantId = null;
if (snapshot is { } stateSnapshot
    && stateSnapshot.TryGetProperty("state", out var readyState)
    && readyState.ValueKind == JsonValueKind.Object
    && readyState.TryGetProperty("variantId", out var vid)
    && vid.ValueKind == JsonValueKind.String)
{
    variantId = vid.GetString();
}
Check("ready state carries variantId", !string.IsNullOrWhiteSpace(variantId), variantId ?? "(missing)");
var selectedTarget = snapshot is not null && snapshot.Value.TryGetProperty("selectedTarget", out var target)
    ? target.GetString()
    : null;
Check("selectedTarget names the cohere model", selectedTarget?.Contains("cohere", StringComparison.OrdinalIgnoreCase) == true, selectedTarget ?? "(null)");

var setEnabled = await CallAsync(2, """{"SetEnabled":{"enabled":true,"retryFailedModel":false}}""");
Check("SetEnabled replies Unit", ReplyString(setEnabled) == "Unit", setEnabled?.ToString() ?? "(no reply)");

// The CLI sends the identifier as recording_id; the shim has to accept that spelling.
var openObject = await CallAsync(3, """{"Open":{"recording_id":"probe-session"}}""");
Check("Open with recording_id replies Unit", ReplyString(openObject) == "Unit", openObject?.ToString() ?? "(no reply)");

// The helper sends Open's identifier as a bare JSON string; that is the form that must work.
var open = await CallAsync(4, """{"Open":"test-session"}""");
Check("Open with a bare string id replies Unit", ReplyString(open) == "Unit", open?.ToString() ?? "(no reply)");

await Task.Delay(TimeSpan.FromSeconds(recordSeconds));

var activeRecording = events
    .Where(e => e.TryGetProperty("type", out var t) && t.GetString() == "state")
    .Where(e => e.TryGetProperty("snapshot", out var s) && s.ValueKind == JsonValueKind.Object)
    .Select(e => e.GetProperty("snapshot"))
    .Where(s => s.TryGetProperty("recording", out var r) && r.ValueKind == JsonValueKind.Object)
    .Select(s => s.GetProperty("recording"))
    // Select by id: the object-form probe opens its own session first, and its "active"
    // event can arrive after this one because capture start is asynchronous.
    .FirstOrDefault(r => r.TryGetProperty("status", out var st) && st.GetString() == "active"
        && r.TryGetProperty("recordingId", out var activeId) && activeId.GetString() == "test-session");
Check("state event reports an active recording", activeRecording.ValueKind == JsonValueKind.Object, "(no active recording event)");
var recId = activeRecording.ValueKind == JsonValueKind.Object
    && activeRecording.TryGetProperty("recordingId", out var rid) && rid.ValueKind == JsonValueKind.String
    ? rid.GetString()
    : null;
Check("recording carries recordingId", recId == "test-session", recId ?? "(missing)");

// The reply enum is externally tagged: {"Finished": {kind, text}}. Unwrapped, the client
// cannot deserialize it and the transcript is lost.
var finishReply = await CallAsync(5, """{"Finish":{"recording_id":"test-session","commit":true}}""");
Check("Finish replies with {Finished: ...}", finishReply is { ValueKind: JsonValueKind.Object } fr && fr.TryGetProperty("Finished", out _), finishReply?.ToString() ?? "(no reply)");
var finish = finishReply is { ValueKind: JsonValueKind.Object } fa && fa.TryGetProperty("Finished", out var inner) && inner.ValueKind == JsonValueKind.Object
    ? inner
    : (JsonElement?)null;
var finishKind = finish is { ValueKind: JsonValueKind.Object } f && f.TryGetProperty("kind", out var fk) ? fk.GetString() : null;
Check("result.kind is committed", finishKind == "committed", finishKind ?? "(missing)");
var text = finish is { ValueKind: JsonValueKind.Object } ft && ft.TryGetProperty("text", out var tx) && tx.ValueKind == JsonValueKind.String
    ? tx.GetString() ?? ""
    : "";
Check("transcript is non-empty", !string.IsNullOrWhiteSpace(text), "(empty)");
if (expect.Length > 0)
{
    Check($"transcript mentions '{expect}'", text.Contains(expect, StringComparison.OrdinalIgnoreCase), text);
}

// The transcript reply is the slowest response the shim sends; the pipe has to survive it.
var afterFinish = await CallAsync(6, """{"AcknowledgeOperationError":{}}""");
Check("connection still usable after Finish", ReplyString(afterFinish) == "Unit", afterFinish?.ToString() ?? "(no reply)");

// Copilot CLI 1.0.123 drops the whole pipe when an event lands on the heels of the Finish
// reply, which it then reports as "Voice engine error: Error: Voice connection closed" right
// after inserting the text. The transcript belongs in the reply and nowhere else.
var previews = events.Where(e => e.TryGetProperty("type", out var eventType) && eventType.GetString() == "sessionPreview").ToList();
Check("no sessionPreview event accompanies Finish", previews.Count == 0, $"{previews.Count} sent");

Console.WriteLine($"TRANSCRIPT: {text}");
Console.WriteLine($"{failures.Count} failure(s)");
return failures.Count == 0 ? 0 : 1;

static async Task<bool> ReadExactAsync(Stream stream, byte[] buffer, CancellationToken ct)
{
    var offset = 0;
    while (offset < buffer.Length)
    {
        var read = await stream.ReadAsync(buffer.AsMemory(offset), ct);
        if (read <= 0) return false;
        offset += read;
    }

    return true;
}



