#Requires -Version 5.1
<#
.SYNOPSIS
    Install cohere-transcribe-ui on Windows 10/11.

.DESCRIPTION
    Creates (or reuses) a virtual environment, installs torch + torchaudio for the
    requested backend, installs the remaining requirements and optionally downloads
    the model weights, then prints the command needed to run the server.

.PARAMETER TorchBackend
    auto (default) picks cuda when nvidia-smi is present, otherwise cpu.
    dml is accepted but refuses to install: torch-directml pins torch==2.4.1 and
    transformers >= 5.27 requires torch >= 2.6. See WINDOWS.md.

.PARAMETER Full
    Also download the 2B model (about 4.3 GB) so --full can be used.

.EXAMPLE
    .\setup-windows.ps1
    .\setup-windows.ps1 -TorchBackend cuda -Full
#>
[CmdletBinding()]
param(
    [ValidateSet('auto', 'cpu', 'cuda', 'rocm', 'dml')]
    [string]$TorchBackend = 'auto',

    [string]$Python = '',
    [string]$Venv = '.venv',
    [switch]$Full,
    [switch]$SkipModels,
    [switch]$InstallFfmpeg,
    [string]$CudaIndex = 'cu130'
)

$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath $PSScriptRoot

function Write-Step([string]$Message) { Write-Host "`n==> $Message" -ForegroundColor Cyan }

function Invoke-Pip {
    param([Parameter(ValueFromRemainingArguments = $true)][string[]]$PipArgs)
    & $script:venvPy -m pip @PipArgs
    if ($LASTEXITCODE -ne 0) { throw "pip $($PipArgs -join ' ') failed (exit code $LASTEXITCODE)" }
}

# Windows PowerShell 5.1 does not quote arguments for native executables, so a
# `-c "code with spaces"` snippet arrives at Python mangled (and double quotes are
# dropped outright). Running snippets from a temp file behaves identically in 5.1
# and 7+.
function Invoke-PythonSnippet {
    param([Parameter(Mandatory = $true)][string]$Code)
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('ctui_' + [guid]::NewGuid().ToString('N') + '.py')
    Set-Content -LiteralPath $tmp -Value $Code -Encoding ASCII
    try { & $script:venvPy $tmp } finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
}

# ---------------------------------------------------------------- Python 3.11+
Write-Step 'Looking for a 64-bit Python 3.11 interpreter or newer'
$candidates = if ($Python) { @(, @($Python, @())) } else {
    @(
        @('py', @('-3.13')),
        @('py', @('-3.12')),
        @('py', @('-3.11')),
        @('py', @('-3.14')),
        @('python', @())
    )
}
# Single quotes only: Windows PowerShell 5.1 drops double quotes when building a
# command line for a native executable, which silently mangles the probe.
$probe = 'import struct,sys; print(str(sys.version_info[0]) + chr(46) + str(sys.version_info[1])); print(8*struct.calcsize(chr(80)))'
$baseExe = $null
$baseArgs = @()
foreach ($candidate in $candidates) {
    $exe, $prefix = $candidate[0], $candidate[1]
    if (-not (Get-Command $exe -ErrorAction SilentlyContinue)) { continue }
    # A missing interpreter writes to stderr, and 5.1 turns stderr into a
    # terminating error while $ErrorActionPreference is Stop, so relax it locally.
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $out = @(& $exe @prefix -c $probe 2>&1 | ForEach-Object { "$_".Trim() }) } catch { $out = @() }
    $ErrorActionPreference = $previous
    if ($LASTEXITCODE -ne 0) { continue }
    $version = @($out | Where-Object { $_ -match '^\d+\.\d+$' }) | Select-Object -First 1
    $bits = @($out | Where-Object { $_ -match '^(32|64)$' }) | Select-Object -First 1
    if (-not $version -or -not $bits) { continue }
    if ([int]$bits -ne 64) { Write-Host "  skipped $exe $version (32-bit)"; continue }
    $parts = $version.Split('.') | ForEach-Object { [int]$_ }
    if (($parts[0] -lt 3) -or ($parts[0] -eq 3 -and $parts[1] -lt 11)) {
        Write-Host "  skipped $exe $version (needs 3.11+)"
        continue
    }
    $baseExe, $baseArgs = $exe, $prefix
    Write-Host "  using $exe $version (64-bit)"
    break
}
if (-not $baseExe) {
    throw 'No 64-bit Python 3.11+ found. Install one (winget install Python.Python.3.12) and rerun, or pass -Python PATH.'
}

# ------------------------------------------------------------------- venv
Write-Step "Preparing virtual environment '$Venv'"
if (-not (Test-Path (Join-Path $Venv 'Scripts\python.exe'))) {
    & $baseExe @baseArgs -m venv $Venv
    if ($LASTEXITCODE -ne 0) { throw 'Failed to create the virtual environment' }
}
$script:venvPy = (Resolve-Path (Join-Path $Venv 'Scripts\python.exe')).Path
Write-Host "  $script:venvPy"
Invoke-Pip install --upgrade pip setuptools wheel --quiet

# --------------------------------------------------------------- backend
if ($TorchBackend -eq 'auto') {
    $TorchBackend = if (Get-Command nvidia-smi -ErrorAction SilentlyContinue) { 'cuda' } else { 'cpu' }
    Write-Host "  auto-selected '$TorchBackend'"
}
if ($TorchBackend -eq 'dml') {
    Write-Warning @'
DirectML cannot be installed: the only torch-directml release (0.2.5.dev240914, Sep 2024)
hard-pins torch==2.4.1 and stops at Python 3.12, while transformers >= 5.27 (the first
release with cohere_asr_v2) requires torch >= 2.6. Installing it would break the app, so
this run falls back to the CPU build. Use -TorchBackend rocm for AMD GPUs (experimental),
or run the server with --device dml later to see the same check at runtime.
'@
    $TorchBackend = 'cpu'
}

Write-Step "Installing torch and torchaudio ($TorchBackend)"
switch ($TorchBackend) {
    'cpu' { Invoke-Pip install torch torchaudio --index-url 'https://download.pytorch.org/whl/cpu' }
    'cuda' {
        Invoke-Pip install torch torchaudio --index-url "https://download.pytorch.org/whl/$CudaIndex"
    }
    'rocm' {
        Write-Warning ('ROCm on Windows is experimental: the wheels are nightlies built for a GPU ' +
            'family (gfx110X here). Radeon iGPUs such as the 780M are often unsupported; if torch ' +
            'reports no CUDA device, use -TorchBackend cpu instead.')
        Invoke-Pip install --pre --index-url 'https://rocm.nightlies.amd.com/v2/gfx110X-all/' torch torchaudio
    }
}

Write-Step 'Installing application requirements'
Invoke-Pip install -r 'requirements-windows.txt'

# ------------------------------------------------------------------ ffmpeg
Write-Step 'Locating ffmpeg'
if ($InstallFfmpeg -and -not (Get-Command ffmpeg -ErrorAction SilentlyContinue)) {
    if (Get-Command winget -ErrorAction SilentlyContinue) {
        winget install --id Gyan.FFmpeg -e --accept-source-agreements --accept-package-agreements
        $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User')
    } else {
        Write-Warning 'winget is not available; install ffmpeg manually or rely on the bundled imageio-ffmpeg build.'
    }
}
$ffmpegPath = Invoke-PythonSnippet @'
import shutil
print(shutil.which("ffmpeg") or "")
'@
$ffmpegPath = @($ffmpegPath | Where-Object { $_ }) | Select-Object -First 1
if (-not $ffmpegPath) {
    $ffmpegPath = Invoke-PythonSnippet @'
from imageio_ffmpeg import get_ffmpeg_exe
print(get_ffmpeg_exe())
'@
    $ffmpegPath = @($ffmpegPath | Where-Object { $_ }) | Select-Object -First 1
    Write-Host '  ffmpeg is not on PATH; using the bundled imageio-ffmpeg build (audio/video still work)'
}
Write-Host "  $ffmpegPath"

# ------------------------------------------------------------------ models
if ($SkipModels) {
    Write-Step 'Skipping model download (-SkipModels)'
} else {
    Write-Step 'Downloading model weights (Ctrl+C is safe; the cache resumes)'
    $modelArgs = @('server.py', '--download-only')
    if ($Full) { $modelArgs += '--full' }
    & $script:venvPy @modelArgs
    if ($LASTEXITCODE -ne 0) { throw 'Model download failed' }
}

# ------------------------------------------------------------------- report
Write-Step 'Installed'
$report = Invoke-PythonSnippet @'
import platform, torch
print("python ", platform.python_version())
print("torch  ", torch.__version__)
print("device ", "cuda" if torch.cuda.is_available() else "cpu")
'@
$report | ForEach-Object { Write-Host "  $_" }

$disk = [math]::Round((Get-PSDrive $PSScriptRoot.Substring(0, 1)).Free / 1GB, 1)
if ($disk -lt 10) { Write-Warning "Only $disk GB free on this drive; the full 2B model needs about 5 GB more." }
Write-Host @"

Start the server with either:
    .\$Venv\Scripts\python.exe server.py
    .\run-windows.ps1            # same thing, plus -Full / -Port / -Device switches

Then open http://127.0.0.1:8777/ - see WINDOWS.md for the CPU/GPU notes.
"@ -ForegroundColor Green
