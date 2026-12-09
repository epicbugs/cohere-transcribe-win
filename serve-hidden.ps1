#Requires -Version 5.1
<#
.SYNOPSIS
    Run the transcribe server with no window, writing output to log files.

.DESCRIPTION
    Body of the "Cohere Transcribe Server" scheduled task created by
    install-server-task.ps1; start it with Start-ScheduledTask and stop it with
    .\install-server-task.ps1 -Stop (Task Scheduler's own stop only kills the
    task's first process, so the stop path kills python explicitly).

    Two details matter here and are easy to get wrong:

    * The redirect is done by Start-Process, not PowerShell's *>> operator.
      Capturing a native command's stderr through a PowerShell pipeline turns
      python's first warning into a terminating error under
      ErrorActionPreference=Stop, which kills the server before it binds the
      port and leaves an empty log.
    * python is started directly rather than via run-windows.ps1, so the task
      owns one process instead of a powershell/powershell/python chain that a
      task stop leaves half-alive. Keep this list of arguments in step with
      run-windows.ps1 (server.py --host --port --device, HF env vars below).

    The server always binds 127.0.0.1 only, and the launcher refuses to start a
    second copy when the port already answers - a duplicate would fail to bind
    and truncate the logs you would want to read.
#>
[CmdletBinding()]
param(
    [string]$LogDirectory = (Join-Path $env:TEMP 'cohere-transcribe'),
    [int]$Port = 8777,
    [string]$BindAddress = '127.0.0.1',
    [ValidateSet('auto', 'cpu', 'cuda', 'mps', 'dml')]
    [string]$Device = 'auto'
)

$ErrorActionPreference = 'Continue'

New-Item -ItemType Directory -Force -Path $LogDirectory | Out-Null
$outLog = Join-Path $LogDirectory 'server.out.log'
$errLog = Join-Path $LogDirectory 'server.err.log'
$launcherLog = Join-Path $LogDirectory 'launcher.log'

$python = Join-Path $PSScriptRoot '.venv\Scripts\python.exe'
if (-not (Test-Path $python)) { throw 'No virtual environment found. Run .\setup-windows.ps1 first.' }

# Launcher messages go to their own file: Start-Process truncates the two
# redirect targets, so nothing written to them beforehand would survive.
function Write-LauncherLog([string]$Message) {
    "[{0:yyyy-MM-dd HH:mm:ss}] {1}" -f (Get-Date), $Message |
        Out-File -FilePath $launcherLog -Append -Encoding utf8
}

try {
    Invoke-RestMethod -Uri "http://${BindAddress}:$Port/info" -TimeoutSec 3 | Out-Null
    Write-LauncherLog "server already answering on port $Port; not starting a second copy"
    exit 0
}
catch { }

# Keep one previous run for context.
foreach ($log in $outLog, $errLog) {
    if (Test-Path $log) { Move-Item -LiteralPath $log -Destination "$log.1" -Force }
}

Write-LauncherLog "starting $Device on ${BindAddress}:$Port"

# huggingface_hub copies (rather than symlinks) blobs when Developer Mode is off.
$env:HF_HUB_DISABLE_SYMLINKS_WARNING = '1'
$env:PYTHONUTF8 = '1'

$serverArgs = @{
    FilePath               = $python
    ArgumentList           = @('server.py', '--host', $BindAddress, '--port', "$Port", '--device', $Device)
    WorkingDirectory       = $PSScriptRoot
    NoNewWindow            = $true
    Wait                   = $true
    PassThru               = $true
    RedirectStandardOutput = $outLog
    RedirectStandardError  = $errLog
}

$proc = Start-Process @serverArgs

Write-LauncherLog "server (pid $($proc.Id)) exited with code $($proc.ExitCode)"
exit $proc.ExitCode
