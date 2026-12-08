<#
.SYNOPSIS
    Exercises cohere-voice-shim without Copilot.

.DESCRIPTION
    Generates (or reuses) a 16 kHz mono WAV, starts the shim against a throwaway
    named pipe, then runs test-client, which speaks the same length-prefixed
    JSON-RPC the CLI's native voice client uses: Connect, SetEnabled, Open,
    Finish(commit). Prints the shim log and exits non-zero if an assertion failed.

    Requires the Cohere server to be up (see ..\run-windows.ps1) unless the shim
    is pointed elsewhere with COHERE_TRANSCRIBE_URL.

.EXAMPLE
    .\test-shim.ps1
    .\test-shim.ps1 -Wav .\sample.wav -Expected "quick brown fox"
    .\test-shim.ps1 -Mic -RecordSeconds 6      # capture from the default microphone
#>
[CmdletBinding()]
param(
    [string]$Wav,
    [string]$Expected = "",
    [string]$Model = "",
    [string]$ShimExe = "",
    [string]$ClientExe = "",
    [double]$RecordSeconds = 0,
    [switch]$Mic,
    [switch]$KeepShim
)

$ErrorActionPreference = 'Stop'

if (-not $ShimExe) { $ShimExe = Join-Path $PSScriptRoot 'out\cohere-voice-shim.exe' }
if (-not $ClientExe) { $ClientExe = Join-Path $PSScriptRoot 'test-client\bin\Release\net11.0\cohere-voice-test-client.exe' }

if ($Mic) {
    if ($RecordSeconds -le 0) { $RecordSeconds = 5 }
}
elseif (-not $Wav) {
    $Wav = Join-Path $env:TEMP 'cohere-voice-shim-test.wav'
    Add-Type -AssemblyName System.Speech
    $format = New-Object System.Speech.AudioFormat.SpeechAudioFormatInfo(
        16000,
        [System.Speech.AudioFormat.AudioBitsPerSample]::Sixteen,
        [System.Speech.AudioFormat.AudioChannel]::Mono)
    $synth = New-Object System.Speech.Synthesis.SpeechSynthesizer
    $synth.SetOutputToWaveFile($Wav, $format)
    $synth.Speak("The quick brown fox jumps over the lazy dog near the riverbank.")
    $synth.Dispose()
    if (-not $Expected) { $Expected = "quick brown fox" }
}

if (-not (Test-Path $ShimExe)) {
    throw "shim not built: $ShimExe (run: dotnet publish -c Release -r win-x64 --self-contained false -p:PublishSingleFile=true -o out)"
}
if (-not (Test-Path $ClientExe)) {
    throw "test client not built: $ClientExe (run: dotnet build -c Release test-client)"
}

$pipeName = 'cohere-voice-shim-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
$config = [ordered]@{
    home     = Join-Path $env:USERPROFILE '.copilot'
    cache    = Join-Path $env:LOCALAPPDATA 'copilot'
    endpoint = '\\.\pipe\' + $pipeName
    boot     = [ordered]@{ enabled = $true; selectedModel = $null; selectedDevice = $null }
} | ConvertTo-Json -Compress -Depth 4

$env:COPILOT_VOICE_SERVICE_CONFIG = $config
if ($Mic) {
    Remove-Item Env:COHERE_VOICE_SHIM_WAV -ErrorAction SilentlyContinue
}
else {
    $env:COHERE_VOICE_SHIM_WAV = (Resolve-Path $Wav).Path
    if ($RecordSeconds -le 0) { $RecordSeconds = 1 }
}
$env:COHERE_VOICE_SHIM_LOG_DIR = (Join-Path $PSScriptRoot 'out')
if ($Model) { $env:COHERE_VOICE_SHIM_MODEL = $Model }

$log = Join-Path $PSScriptRoot 'out\shim.log'
Remove-Item $log -ErrorAction SilentlyContinue

$shim = Start-Process -FilePath $ShimExe -PassThru -WindowStyle Hidden
$exit = 1
try {

    $clientArgs = @('--pipe', $pipeName)
    if ($Expected) { $clientArgs += @('--expect', $Expected) }
    $clientArgs += @('--record-seconds', $RecordSeconds.ToString([System.Globalization.CultureInfo]::InvariantCulture))
    & $ClientExe @clientArgs
    $exit = $LASTEXITCODE
}
finally {
    if ($KeepShim) {
        Write-Host "shim left running: PID $($shim.Id)"
    }
    elseif (-not $shim.HasExited) {
        Stop-Process -Id $shim.Id -Force -ErrorAction SilentlyContinue
    }

    Write-Host ""
    Write-Host "shim log: $log"
    if (Test-Path $log) { Get-Content $log | ForEach-Object { "  $_" } }
}

exit $exit


