#Requires -Version 5.1
<#
.SYNOPSIS
    Start the cohere-transcribe-ui server on Windows.

.EXAMPLE
    .\run-windows.ps1
    .\run-windows.ps1 -Full -Port 9000 -Device cpu -Threads 8
    .\run-windows.ps1 -Port 8777 -Full -Extra --ffmpeg C:\tools\ffmpeg.exe
#>
[CmdletBinding()]
param(
    [ValidateSet('auto', 'cpu', 'cuda', 'mps', 'dml')]
    [string]$Device = 'auto',

    [string]$BindAddress = '127.0.0.1',
    [int]$Port = 8777,
    [int]$Threads = 0,
    [switch]$Full,

    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$Extra
)

$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath $PSScriptRoot

$python = Join-Path $PSScriptRoot '.venv\Scripts\python.exe'
if (-not (Test-Path $python)) {
    throw 'No virtual environment found. Run .\setup-windows.ps1 first.'
}

# huggingface_hub copies (rather than symlinks) blobs when Developer Mode is off;
# that is expected on Windows, so silence the warning it prints on every run.
$env:HF_HUB_DISABLE_SYMLINKS_WARNING = '1'
$env:PYTHONUTF8 = '1'

$serverArgs = @('server.py', '--host', $BindAddress, '--port', "$Port", '--device', $Device)
if ($Threads -gt 0) { $serverArgs += @('--threads', "$Threads") }
if ($Full) { $serverArgs += '--full' }
if ($Extra) { $serverArgs += $Extra }

Write-Host ("Starting: {0} {1}" -f $python, ($serverArgs -join ' ')) -ForegroundColor Cyan
& $python @serverArgs
exit $LASTEXITCODE
