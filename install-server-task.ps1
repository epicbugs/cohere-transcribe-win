#Requires -Version 5.1
<#
.SYNOPSIS
    Keep the transcribe server available without holding a terminal open:
    registers a hidden scheduled task that starts it at logon.

.DESCRIPTION
    Copilot's /voice only talks to a helper that, in turn, posts audio to
    http://127.0.0.1:8777/transcribe. If that server is started from a shell -
    including an agent session's shell - it dies with the shell and dictation
    fails with a connection error. The task registered here owns the process
    instead, so it survives closing terminals, logging off and rebooting, and
    it logs to %TEMP%\cohere-transcribe\server.out.log and server.err.log.

    The task runs as the current user with a limited token, only while that
    user is logged on, and starting it twice is ignored rather than starting a
    second copy on the same port.

    By default the task runs serve-hidden.ps1 from this checkout. -Publish
    mirrors the runtime (server.py, index.html, serve-hidden.ps1, .venv) into
    %LOCALAPPDATA%\Programs\cohere-transcribe-win\server and registers the task
    against that copy, which makes the checkout disposable - at the cost of
    about 1 GB duplicated and a re-publish whenever server.py changes.

.EXAMPLE
    .\install-server-task.ps1
    .\install-server-task.ps1 -NoStart
    .\install-server-task.ps1 -Publish
    .\install-server-task.ps1 -ServerRoot D:\apps\cohere-server
    .\install-server-task.ps1 -Stop
    .\install-server-task.ps1 -Uninstall
    .\install-server-task.ps1 -Status
#>
[CmdletBinding()]
param(
    [string]$TaskName = 'Cohere Transcribe Server',
    [string]$ServerRoot,
    [switch]$Publish,
    [string]$PublishRoot = (Join-Path $env:LOCALAPPDATA 'Programs\cohere-transcribe-win\server'),
    [switch]$Uninstall,
    [switch]$Stop,
    [switch]$Status,
    [switch]$NoStart,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'

# Mirrored, not hand-picked: server.py resolves index.html from its own folder and
# serve-hidden.ps1 resolves .venv from $PSScriptRoot, so the copy has to be complete.
# The model cache is not here - it lives in %USERPROFILE%\.cache\huggingface.
$publishExcludeDirs = @('.git', 'copilot-voice-shim', 'fly', '__pycache__')

function Publish-Runtime([string]$Target) {
    if (-not (Test-Path $Target)) { New-Item -ItemType Directory -Force -Path $Target | Out-Null }
    # /MIR keeps a re-publish in step with the checkout; /XD drops what the server never
    # reads. Only the checkout's own __pycache__ goes - the bytecode caches inside
    # .venv\Lib\site-packages are worth keeping, they are what makes a logon start fast.
    $roboArgs = @($PSScriptRoot, $Target, '/MIR', '/R:1', '/W:1', '/NFL', '/NDL', '/NJH', '/NJS')
    foreach ($dir in $publishExcludeDirs) { $roboArgs += '/XD'; $roboArgs += (Join-Path $PSScriptRoot $dir) }
    & robocopy @roboArgs | Out-Null
    # robocopy reports success in bits: 0-7 are fine, 8+ means a file was left behind.
    if ($LASTEXITCODE -ge 8) { throw "robocopy failed copying the runtime to $Target (exit $LASTEXITCODE)" }
    $global:LASTEXITCODE = 0
}

if ($Publish) {
    $ServerRoot = $PublishRoot
}
elseif (-not $ServerRoot) {
    $ServerRoot = $PSScriptRoot
}

$launcher = [IO.Path]::Combine($ServerRoot, 'serve-hidden.ps1')
$logDir = Join-Path $env:TEMP 'cohere-transcribe'

function Get-ServerProcess {
    Get-CimInstance Win32_Process -Filter "Name='python.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -like '*server.py*--port 8777*' }
}

if ($Status) {
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($task) {
        $info = Get-ScheduledTaskInfo -TaskName $TaskName
        "task      : $TaskName ($($task.State))"
        "last run  : $($info.LastRunTime)  result 0x{0:X}" -f $info.LastTaskResult
        "next run  : $($info.NextRunTime)"
        $actionPath = @($task.Actions | ForEach-Object { if ($_.Arguments -match '-File\s+"?([^"]+)"?') { $matches[1] } }) -join '; '
        "launcher  : $actionPath"
    }
    else {
        "task      : not registered"
    }

    $procs = @(Get-ServerProcess)
    if ($procs) {
        foreach ($p in $procs) {
            $parent = Get-CimInstance Win32_Process -Filter "ProcessId=$($p.ParentProcessId)" -ErrorAction SilentlyContinue
            "server    : pid $($p.ProcessId), parent $($p.ParentProcessId) $($parent.Name)"
        }
    }
    else {
        'server    : not running'
    }

    try {
        $info = Invoke-RestMethod -Uri 'http://127.0.0.1:8777/info' -TimeoutSec 5
        "endpoint  : http://127.0.0.1:8777  $($info.device)"
    }
    catch {
        'endpoint  : http://127.0.0.1:8777 not answering'
    }
    foreach ($name in 'server.out.log', 'server.err.log') {
        $file = Join-Path $logDir $name
        $detail = if (Test-Path $file) { " ($([Math]::Round((Get-Item $file).Length / 1KB, 1)) KB, written $((Get-Item $file).LastWriteTime.ToString('HH:mm:ss')))" } else { ' (none yet)' }
        "log       : $file$detail"
    }
    return
}

# Task Scheduler's stop only terminates the task's first process, leaving python
# orphaned and the port held, so stop it explicitly first.
function Stop-Server {
    $stopped = 0
    # Two pythons can match (server.py spawns a child), and killing the parent takes the
    # child with it, so a later Kill lands on a dead pid - that is not a failure.
    foreach ($proc in @(Get-ServerProcess)) {
        Write-Host "stopping server pid $($proc.ProcessId)"
        $p = Get-Process -Id $proc.ProcessId -ErrorAction SilentlyContinue
        if ($p) {
            # A parent/child pair dies together, so the second Kill lands on a stale handle
            # and throws "Access is denied" - the port check below is the real verdict.
            try { $p.Kill() } catch { }
        }
        $stopped++
    }
    if ($stopped -eq 0) { return 0 }
    for ($i = 0; $i -lt 20; $i++) {
        Start-Sleep -Milliseconds 500
        try { Invoke-RestMethod -Uri 'http://127.0.0.1:8777/info' -TimeoutSec 2 | Out-Null } catch { return $stopped }
    }
    throw 'server still answering 10 s after being killed'
}

if ($Stop) {
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($task -and $task.State -eq 'Running') { Stop-ScheduledTask -TaskName $TaskName }
    $count = Stop-Server
    if ($count -eq 0) { 'no server process was running' } else { "stopped $count server process(es)" }
    return
}

if ($Uninstall) {
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($task) {
        if ($task.State -eq 'Running') { Stop-ScheduledTask -TaskName $TaskName }
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        "removed task: $TaskName"
    }
    else {
        "no task named $TaskName"
    }

    Stop-Server | Out-Null
    return
}

if ($Publish) {
    $sourceLauncher = Join-Path $PSScriptRoot 'serve-hidden.ps1'
    if (-not (Test-Path $sourceLauncher)) { throw "launcher missing: $sourceLauncher" }
}
elseif (-not (Test-Path $launcher)) { throw "launcher missing: $launcher" }

$action = New-ScheduledTaskAction -Execute 'powershell.exe' `
    -Argument ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f $launcher)

$trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
# The model takes a few seconds to load; a short delay keeps logon responsive.
$trigger.Delay = 'PT20S'

$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -StartWhenAvailable -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit ([TimeSpan]::Zero)

$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited

if ($DryRun) {
    if ($Publish) { "would publish: $PSScriptRoot -> $ServerRoot" }
    "would register: $TaskName"
    "  action   : powershell.exe $($action.Arguments)"
    "  trigger  : at logon of $env:USERNAME, 20 s delay"
    "  logs     : $logDir  (server.out.log, server.err.log)"
    return
}

if ($Publish) {
    # The copy's .venv is what the task will load, so a running server would lock it.
    if (@(Get-ServerProcess).Count -gt 0) {
        Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        Stop-Server | Out-Null
    }
    Publish-Runtime $ServerRoot
    if (-not (Test-Path $launcher)) { throw "launcher missing after publish: $launcher" }
    "published runtime: $PSScriptRoot -> $ServerRoot"
}

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger `
    -Settings $settings -Principal $principal -Description 'Serves cohere-transcribe-ui on 127.0.0.1:8777 for Copilot /voice' `
    -Force | Out-Null
"registered task: $TaskName"

if (-not $NoStart) {
    Start-ScheduledTask -TaskName $TaskName
    'started; waiting for http://127.0.0.1:8777/info ...'
    $deadline = (Get-Date).AddSeconds(120)
    $ok = $false
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 2
        try {
            $info = Invoke-RestMethod -Uri 'http://127.0.0.1:8777/info' -TimeoutSec 3
            "ready: $($info.device)  models=$($info.models.key -join ',')"
            $ok = $true
            break
        }
        catch { }
    }
    if (-not $ok) {
        "not answering yet; check $logDir\server.err.log"
        exit 1
    }

    foreach ($p in @(Get-ServerProcess)) {
        $parent = Get-CimInstance Win32_Process -Filter "ProcessId=$($p.ParentProcessId)" -ErrorAction SilentlyContinue
        "server pid $($p.ProcessId), parent $($p.ParentProcessId) $($parent.Name)"
    }
}