<#
.SYNOPSIS
    Dictate into any window with the local cohere-transcribe-ui server.

.DESCRIPTION
    Records your microphone with ffmpeg, POSTs the clip to /transcribe on the
    local cohere-transcribe-ui server, then puts the text on the clipboard and,
    when asked, pastes it into the window that had focus.

.EXAMPLE
    .\dictate.ps1
    Records until you press Enter. Prints the text and copies it to the clipboard.

.EXAMPLE
    .\dictate.ps1 -Listen
    Global Ctrl+Alt+Space toggle. Speak, press Ctrl+Alt+Space again, and the text
    is pasted into whatever window had focus (e.g. the Copilot CLI prompt).

.EXAMPLE
    .\dictate.ps1 -Listen -Hotkey Ctrl+Space
    Use the same gesture as Copilot CLI's own voice mode. Ctrl+Space is global, so
    it also takes that shortcut away from every other app (IDE completion, IME
    switching), which is why Ctrl+Alt+Space is the default.

.EXAMPLE
    .\dictate.ps1 -File C:\clip.wav -Language de
    Transcribes an existing audio file.

.EXAMPLE
    .\dictate.ps1 -ListDevices
    Lists the DirectShow audio devices ffmpeg can record from.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$Server = 'http://127.0.0.1:8777',
    [string]$Device,
    [string]$Language = 'en',
    [ValidateSet('verbatim', 'clean')][string]$Mode = 'verbatim',
    [ValidateSet('nano', 'full')][string]$Model = 'nano',
    [string]$File,
    [int]$Seconds = 0,
    [switch]$Listen,
    [switch]$Paste,
    [switch]$NoPaste,
    [switch]$ListDevices,
    [switch]$TestPaste,
    [string]$Hotkey = 'Ctrl+Alt+Space',
    [int]$StopAfter = 0,
    [double]$Gain = 0,
    [string]$Ffmpeg
)

$ErrorActionPreference = 'Stop'

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public class DctNative {
    [StructLayout(LayoutKind.Sequential)]
    public struct MSG {
        public IntPtr hwnd;
        public uint message;
        public IntPtr wParam;
        public IntPtr lParam;
        public uint time;
        public int x;
        public int y;
    }
    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool RegisterHotKey(IntPtr hWnd, int id, uint fsModifiers, uint vk);
    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool UnregisterHotKey(IntPtr hWnd, int id);
    [DllImport("user32.dll")]
    public static extern bool PeekMessage(out MSG lpMsg, IntPtr hWnd, uint wMsgFilterMin, uint wMsgFilterMax, uint wRemoveMsg);
    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();
    [DllImport("kernel32.dll")]
    public static extern uint GetCurrentThreadId();
    [DllImport("user32.dll")]
    public static extern short GetAsyncKeyState(int vKey);
    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr hWnd);
}
'@

$WM_HOTKEY = 0x0312
$MOD_ALT, $MOD_CONTROL, $MOD_SHIFT, $MOD_WIN, $MOD_NOREPEAT = 0x0001, 0x0002, 0x0004, 0x0008, 0x4000
$VK_SPACE = 0x20
$PM_REMOVE = 0x0001

function ConvertTo-Hotkey {
    # 'Ctrl+Space' -> the modifiers and virtual-key code RegisterHotKey wants
    param([string]$Spec)
    $mod = 0
    $key = $null
    foreach ($part in ($Spec -split '\+')) {
        $p = $part.Trim()
        if (-not $p) { continue }
        $lower = $p.ToLower()
        if ($lower -eq 'ctrl' -or $lower -eq 'control') { $mod = $mod -bor $MOD_CONTROL }
        elseif ($lower -eq 'alt') { $mod = $mod -bor $MOD_ALT }
        elseif ($lower -eq 'shift') { $mod = $mod -bor $MOD_SHIFT }
        elseif ($lower -eq 'win' -or $lower -eq 'windows' -or $lower -eq 'meta') { $mod = $mod -bor $MOD_WIN }
        elseif ($key) { throw "hotkey '$Spec' names more than one key ('$key' and '$p')" }
        else { $key = $p }
    }
    if (-not $key) { throw "hotkey '$Spec' has no key; write it like Ctrl+Space or Ctrl+Alt+D" }
    if ($key -match '^[A-Za-z]$') { $vk = [int][char]$key.ToUpper() }
    elseif ($key -match '^[0-9]$') { $vk = 0x30 + [int]$key }
    elseif ($key -match '^(?i)F([1-9]|1[0-9]|2[0-4])$') { $vk = 0x70 + [int]$key.Substring(1) - 1 }
    elseif ($key -match '^(?i)space$') { $vk = $VK_SPACE }
    elseif ($key -match '^(?i)enter$') { $vk = 0x0D }
    elseif ($key -match '^(?i)tab$') { $vk = 0x09 }
    else { throw "unknown hotkey key '$key'; use A-Z, 0-9, F1-F24, Space, Enter or Tab" }
    if ($mod -eq 0) { throw "hotkey '$Spec' needs a modifier (Ctrl, Alt, Shift or Win)" }
    return @{ Modifiers = [uint32]$mod; Vk = [uint32]$vk; Name = $Spec }
}

function Resolve-Ffmpeg {
    if ($Ffmpeg) {
        if (-not (Test-Path $Ffmpeg)) { throw "ffmpeg not found at '$Ffmpeg'" }
        return (Resolve-Path $Ffmpeg).Path
    }
    $onPath = Get-Command ffmpeg -ErrorAction SilentlyContinue
    if ($onPath) { return $onPath.Source }
    try {
        $info = Invoke-RestMethod "$Server/info" -TimeoutSec 5
        if ($info.ffmpeg -and (Test-Path $info.ffmpeg)) { return $info.ffmpeg }
    } catch { }
    throw 'ffmpeg was not found on PATH and could not be asked of the server; pass -Ffmpeg <path>'
}

function Invoke-FfmpegCapture {
    param([string[]]$Arguments)
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        return (((& $script:ffmpeg @Arguments) 2>&1) | ForEach-Object { "$_" }) -join "`n"
    } finally {
        $ErrorActionPreference = $previous
    }
}

function Get-DshowAudioDevices {
    $out = Invoke-FfmpegCapture -Arguments @('-hide_banner', '-list_devices', 'true', '-f', 'dshow', '-i', 'dummy')
    [regex]::Matches($out, '"([^"]+)"\s+\(audio\)') | ForEach-Object { $_.Groups[1].Value }
}

function Resolve-AudioDevice {
    if ($Device) { return $Device }
    $found = @(Get-DshowAudioDevices)
    if ($found.Count -eq 0) { throw 'no DirectShow audio capture device found; check that a microphone is enabled' }
    return $found[0]
}

function Start-Recorder {
    param([string]$OutPath)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $script:ffmpeg
    $parts = @(
        '-hide_banner', '-loglevel', 'error', '-nostats', '-y',
        '-f', 'dshow', '-i', ("audio=$($script:deviceName)"),
        '-ac', '1', '-ar', '16000', '-c:a', 'pcm_s16le', $OutPath
    )
    $psi.Arguments = ($parts | ForEach-Object { '"' + $_ + '"' }) -join ' '
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardError = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    Start-Sleep -Milliseconds 300
    if ($p.HasExited) {
        $err = $p.StandardError.ReadToEnd().Trim()
        throw "ffmpeg exited immediately while starting the recorder: $err"
    }
    return $p
}

function Stop-Recorder {
    param([System.Diagnostics.Process]$Process)
    try { $Process.StandardInput.WriteLine('q'); $Process.StandardInput.Flush() } catch { }
    if (-not $Process.WaitForExit(10000)) { try { $Process.Kill() } catch { } }
    $err = $Process.StandardError.ReadToEnd().Trim()
    if ($Process.ExitCode -ne 0 -and $err) { Write-Warning "ffmpeg: $err" }
}

function Get-MaxVolume {
    param([string]$Path)
    $out = Invoke-FfmpegCapture -Arguments @('-hide_banner', '-nostats', '-i', $Path, '-af', 'volumedetect', '-f', 'null', 'NUL')
    $m = [regex]::Match($out, 'max_volume:\s*(-?\d+(?:\.\d+)?) dB')
    if ($m.Success) { return [double]$m.Groups[1].Value }
    return $null
}

function Invoke-Transcribe {
    param([string]$Path)
    Add-Type -AssemblyName System.Net.Http
    $client = New-Object System.Net.Http.HttpClient
    try {
        $client.Timeout = [TimeSpan]::FromSeconds(600)
        $form = New-Object System.Net.Http.MultipartFormDataContent
        $bytes = [System.IO.File]::ReadAllBytes($Path)
        $clip = New-Object System.Net.Http.ByteArrayContent (, $bytes)
        $clip.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse('audio/wav')
        $form.Add($clip, 'audio', [System.IO.Path]::GetFileName($Path))
        $form.Add((New-Object System.Net.Http.StringContent $Language), 'language')
        $form.Add((New-Object System.Net.Http.StringContent $Mode), 'mode')
        $form.Add((New-Object System.Net.Http.StringContent $Model), 'model')
        $resp = $client.PostAsync("$Server/transcribe", $form).GetAwaiter().GetResult()
        $body = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        if (-not $resp.IsSuccessStatusCode) {
            $detail = $body
            try { $detail = ($body | ConvertFrom-Json).detail } catch { }
            throw "server returned $([int]$resp.StatusCode): $detail"
        }
        return ($body | ConvertFrom-Json)
    } finally {
        $client.Dispose()
    }
}

function Wait-ModifiersReleased {
    # Ctrl+Alt+Space is the toggle; if those keys are still held the sent Ctrl+V
    # would arrive as Ctrl+Alt+V instead of a plain paste.
    $modifiers = 0x10, 0x11, 0x12, 0x5B
    $deadline = (Get-Date).AddSeconds(2)
    while ((Get-Date) -lt $deadline) {
        $held = $false
        foreach ($vk in $modifiers) {
            if (([DctNative]::GetAsyncKeyState($vk) -band 0x8000) -ne 0) { $held = $true; break }
        }
        if (-not $held) { return }
        Start-Sleep -Milliseconds 25
    }
}

function Send-Text {
    param([string]$Text, [IntPtr]$Hwnd, [bool]$DoPaste)
    if (-not $Text) { Write-Warning 'nothing was transcribed'; return }
    Set-Clipboard -Value $Text
    Write-Host '[copied to clipboard]' -ForegroundColor DarkGray
    if (-not $DoPaste) { return }
    if ($Hwnd -ne [IntPtr]::Zero) {
        [void][DctNative]::SetForegroundWindow($Hwnd)
        Start-Sleep -Milliseconds 150
    }
    Wait-ModifiersReleased
    (New-Object -ComObject WScript.Shell).SendKeys('^v')
    Write-Host ('[pasted with Ctrl+V into window 0x{0}]' -f $Hwnd.ToInt64().ToString('X')) -ForegroundColor DarkGray
}

function Get-PreparedClip {
    param([string]$Path)
    $peak = Get-MaxVolume -Path $Path
    if ($null -ne $peak -and $peak -lt -55) {
        Write-Warning ("the recording is silent (peak {0:N0} dB) - check the microphone mute key and Settings > Privacy > Microphone" -f $peak)
    }
    if ($Gain -eq 0) { return $Path }
    $boosted = Join-Path $tempDir 'boosted.wav'
    $out = Invoke-FfmpegCapture -Arguments @('-hide_banner', '-y', '-i', $Path, '-af', ("volume=$($Gain)dB"), '-ac', '1', '-ar', '16000', $boosted)
    if (-not (Test-Path $boosted)) { throw "could not apply -Gain: $out" }
    return $boosted
}

function Complete-Recording {
    param([System.Diagnostics.Process]$Process, [string]$Path, [IntPtr]$Hwnd)
    Stop-Recorder -Process $Process
    if (-not (Test-Path $Path)) { throw 'the recorder produced no audio file' }
    $info = Get-Item $Path
    if ($info.Length -lt 16000) {
        Write-Warning 'that clip was shorter than half a second; ignoring'
        return
    }
    $clip = Get-PreparedClip -Path $Path
    $result = Invoke-Transcribe -Path $clip
    Write-Host ("[{0:N2}s audio, {1:N2}s to transcribe]" -f $result.duration, $result.elapsed) -ForegroundColor DarkGray
    Write-Host $result.text
    Send-Text -Text $result.text -Hwnd $Hwnd -DoPaste ((-not $NoPaste) -and ($Paste -or $script:isListening))
}

function Test-Server {
    try {
        return Invoke-RestMethod "$Server/info" -TimeoutSec 5
    } catch {
        throw "no transcribe server at $Server - start it with .\run-windows.ps1, or pass -Server <url>"
    }
}

# ---------------------------------------------------------------- main

$script:ffmpeg = Resolve-Ffmpeg
$script:isListening = $false
$devices = @(Get-DshowAudioDevices)
if ($ListDevices) {
    if ($devices.Count -eq 0) { 'no DirectShow audio capture devices' } else { $devices }
    return
}
$script:deviceName = Resolve-AudioDevice
$tempDir = Join-Path $env:TEMP 'cohere-dictate'
if (-not (Test-Path $tempDir)) { New-Item -ItemType Directory -Path $tempDir -Force | Out-Null }

if ($File) {
    if (-not (Test-Path $File)) { throw "no such file: $File" }
    $result = Invoke-Transcribe -Path (Get-PreparedClip -Path (Resolve-Path $File).Path)
    Write-Host ("[{0:N2}s audio, {1:N2}s to transcribe]" -f $result.duration, $result.elapsed) -ForegroundColor DarkGray
    Write-Host $result.text
    Set-Clipboard -Value $result.text
    return
}

if ($TestPaste) {
    $text = 'dictate paste test'
    Write-Host "pasting '$text' into the focused window in 3 seconds - click the window you want it in" -ForegroundColor Cyan
    Start-Sleep -Seconds 3
    Send-Text -Text $text -Hwnd ([DctNative]::GetForegroundWindow()) -DoPaste $true
    return
}

if ($Listen) {
    $id = 1
    $script:isListening = $true
    $null = Test-Server
    $hk = ConvertTo-Hotkey $Hotkey
    if (-not [DctNative]::RegisterHotKey([IntPtr]::Zero, $id, ($hk.Modifiers -bor $MOD_NOREPEAT), $hk.Vk)) {
        throw "could not register the $($hk.Name) hotkey (another program may be using it)"
    }
    try {
        Write-Host "listening on $($hk.Name) (thread $([DctNative]::GetCurrentThreadId())) - device: $script:deviceName" -ForegroundColor Cyan
        Write-Host 'press Ctrl+C to stop' -ForegroundColor DarkGray
        $msg = New-Object DctNative+MSG
        $recorder = $null
        $clipPath = Join-Path $tempDir 'clip.wav'
        $targetHwnd = [IntPtr]::Zero
        $deadline = if ($StopAfter -gt 0) { (Get-Date).AddSeconds($StopAfter) } else { [datetime]::MaxValue }
        while ((Get-Date) -lt $deadline) {
            while ([DctNative]::PeekMessage([ref]$msg, [IntPtr]::Zero, 0, 0, $PM_REMOVE)) {
                if ($msg.message -ne $WM_HOTKEY) { continue }
                if ($null -eq $recorder) {
                    $targetHwnd = [DctNative]::GetForegroundWindow()
                    $recorder = Start-Recorder -OutPath $clipPath
                    [console]::Beep(880, 90) | Out-Null
                } else {
                    [console]::Beep(440, 90) | Out-Null
                    try { Complete-Recording -Process $recorder -Path $clipPath -Hwnd $targetHwnd }
                    catch { Write-Warning $_.Exception.Message }
                    finally { $recorder = $null }
                }
            }
            Start-Sleep -Milliseconds 60
        }
        if ($null -ne $recorder) {
            try { Complete-Recording -Process $recorder -Path $clipPath -Hwnd $targetHwnd }
            catch { Write-Warning $_.Exception.Message }
        }
    } finally {
        [void][DctNative]::UnregisterHotKey([IntPtr]::Zero, $id)
    }
    return
}

$clipPath = Join-Path $tempDir 'clip.wav'
$recorder = $null
$null = Test-Server
try {
    $targetHwnd = [DctNative]::GetForegroundWindow()
    $recorder = Start-Recorder -OutPath $clipPath
    [console]::Beep(880, 90) | Out-Null
    if ($Seconds -gt 0) {
        Write-Host "recording for $Seconds seconds..." -ForegroundColor Cyan
        Start-Sleep -Seconds $Seconds
    } else {
        Write-Host 'recording - press Enter to stop' -ForegroundColor Cyan
        [void](Read-Host)
    }
    [console]::Beep(440, 90) | Out-Null
    Complete-Recording -Process $recorder -Path $clipPath -Hwnd $targetHwnd
    $recorder = $null
} finally {
    if ($null -ne $recorder) { Stop-Recorder -Process $recorder }
}
