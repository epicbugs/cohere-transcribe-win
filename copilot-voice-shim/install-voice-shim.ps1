<#
.SYNOPSIS
    Points Copilot CLI's voice helper at cohere-voice-shim, so /voice transcribes
    with the local Cohere server instead of Foundry Local.

.DESCRIPTION
    Copilot CLI spawns its voice helper found via
        %LOCALAPPDATA%\copilot\pkg\win32-x64\<version>\prebuilds\win32-x64\copilot-voice.path
    The stock pointer holds nothing but an exe filename in that same folder.

    This script backs up the stock filename and writes the shim into the
    pointer. There are three places the exe itself can live:

      (default)         %LOCALAPPDATA%\Programs\cohere-transcribe-win\
                        A normal per-user install directory: it survives deleting
                        the clone, and the pointer keeps working across CLI
                        updates. The copy is launch-tested afterwards, because
                        Defender's ASR rules can refuse a freshly built unsigned
                        exe; if that happens the script stops and tells you which
                        exclusion to add.

      -InRepo           leave the shim in .\out and write its absolute path. No
                        copying, and this repo is usually ASR-excluded already.

      -CopyToPackage    copy into Copilot's own package folder, which upstream
                        behaviour expects but ASR intermittently blocks with
                        "Voice connection closed".

    Any absolute value works because the CLI resolves the pointer through
    PathBuf::join, where an absolute path replaces the package folder.

    Also enables voice in ~/.copilot/settings.json (backed up once).

    A Copilot CLI update installs a new <version> folder and resets the pointer,
    so re-run this after upgrading. uninstall-voice-shim.ps1 reverses it.

.EXAMPLE
    .\install-voice-shim.ps1
    .\install-voice-shim.ps1 -DryRun
    .\install-voice-shim.ps1 -InstallDir D:\tools\cohere-voice
    .\install-voice-shim.ps1 -InRepo           # no copy; run straight from .\out
    .\install-voice-shim.ps1 -CopyToPackage    # only if the package folder is ASR-excluded
#>
[CmdletBinding()]
param(
    [string]$ShimExe = "",
    [string]$CopilotPkgRoot = "",
    [string]$InstallDir = "",
    [switch]$InRepo,
    [switch]$CopyToPackage,
    [switch]$SkipSelfTest,
    [switch]$SkipSettings,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'

$shimName = 'cohere-voice-shim.exe'
# Must match VariantId in Program.cs; the CLI echoes it back in Connect.
$variantId = 'cohere-transcribe-nano:cpu:1'

if (-not $ShimExe) { $ShimExe = Join-Path $PSScriptRoot "out\$shimName" }
if (-not $CopilotPkgRoot) { $CopilotPkgRoot = Join-Path $env:LOCALAPPDATA 'copilot\pkg\win32-x64' }
if (-not $InstallDir) { $InstallDir = Join-Path $env:LOCALAPPDATA 'Programs\cohere-transcribe-win' }

if (-not (Test-Path $ShimExe)) {
    throw "shim not built: $ShimExe (run: dotnet publish -c Release -r win-x64 --self-contained false -p:PublishSingleFile=true -o out)"
}
if (-not (Test-Path $CopilotPkgRoot)) { throw "Copilot CLI package root not found: $CopilotPkgRoot" }

$candidates = Get-ChildItem $CopilotPkgRoot -Directory |
    Where-Object { Test-Path (Join-Path $_.FullName 'prebuilds\win32-x64\copilot-voice.path') } |
    Sort-Object Name -Descending

if (-not $candidates) { throw "no Copilot CLI install with a voice helper under $CopilotPkgRoot" }
if ($candidates.Count -gt 1) {
    Write-Warning "several Copilot CLI versions carry a voice helper: $($candidates.Name -join ', '); installing into $($candidates[0].Name)"
}

$version = $candidates[0].Name
$prebuilds = Join-Path $candidates[0].FullName 'prebuilds\win32-x64'
$pointerPath = Join-Path $prebuilds 'copilot-voice.path'
$stockPath = Join-Path $prebuilds 'copilot-voice.path.stock'
$markerPath = Join-Path $prebuilds 'cohere-voice-shim.install.json'
$current = (Get-Content $pointerPath -Raw).Trim()
$shimFull = (Resolve-Path $ShimExe).Path
$copyPath = Join-Path $prebuilds $shimName
$installPath = Join-Path $InstallDir $shimName

$mode = if ($CopyToPackage) { 'package' } elseif ($InRepo) { 'inrepo' } else { 'installdir' }
$target = switch ($mode) {
    'package' { $shimName }
    'inrepo' { $shimFull }
    default { $installPath }
}
$modeText = switch ($mode) {
    'package' { "copy into package folder ($copyPath)" }
    'inrepo' { "absolute path to the build output ($shimFull)" }
    default { "copy to $installPath" }
}
$installed = [string]::Equals($current, $target, [StringComparison]::OrdinalIgnoreCase)

Write-Host "copilot version : $version"
Write-Host "helper folder   : $prebuilds"
Write-Host "pointer now     : $current"
Write-Host "mode            : $modeText"

if (-not $installed -and -not (Test-Path $stockPath)) {
    if ($DryRun) { Write-Host "[dry-run] would back up pointer to $stockPath" }
    else { Copy-Item $pointerPath $stockPath; Write-Host "backed up stock pointer -> copilot-voice.path.stock ($current)" }
}
elseif ($installed) {
    Write-Host "already installed: copilot-voice.path -> $target" -ForegroundColor Green
}

$stockName = if (Test-Path $stockPath) { (Get-Content $stockPath -Raw).Trim() } else { $current }

function Invoke-LaunchProbe {
    param([string]$Path)
    # The shim exits 2 straight away when COPILOT_VOICE_SERVICE_CONFIG is absent, so a
    # clean 2 proves the image loaded at all -- which is exactly what ASR blocks.
    # Point the probe's log somewhere else so the real shim.log survives.
    $savedLog = $env:COHERE_VOICE_SHIM_LOG_DIR
    $savedCfg = $env:COPILOT_VOICE_SERVICE_CONFIG
    try {
        $env:COHERE_VOICE_SHIM_LOG_DIR = Join-Path $env:TEMP 'cohere-voice-shim-selftest'
        Remove-Item Env:COPILOT_VOICE_SERVICE_CONFIG -ErrorAction SilentlyContinue
        $proc = Start-Process -FilePath $Path -PassThru -WindowStyle Hidden
        if (-not $proc.WaitForExit(15000)) { $proc.Kill(); return 'did not exit within 15 s' }
        if ($proc.ExitCode -ne 2) { return "exit code $($proc.ExitCode), expected 2" }
        return $null
    }
    catch {
        return ($_.Exception.Message -split "`n")[0]
    }
    finally {
        if ($null -eq $savedLog) { Remove-Item Env:COHERE_VOICE_SHIM_LOG_DIR -ErrorAction SilentlyContinue }
        else { $env:COHERE_VOICE_SHIM_LOG_DIR = $savedLog }
        if ($null -ne $savedCfg) { $env:COPILOT_VOICE_SERVICE_CONFIG = $savedCfg }
    }
}

if ($DryRun) {
    switch ($mode) {
        'package' { Write-Host "[dry-run] would copy $shimFull -> $copyPath" }
        'inrepo' { Write-Host "[dry-run] would leave the shim at $shimFull" }
        default {
            Write-Host "[dry-run] would copy $shimFull -> $installPath"
            if (-not $SkipSelfTest) { Write-Host "[dry-run] would launch-test $installPath" }
        }
    }
    if (-not $installed) { Write-Host "[dry-run] would set copilot-voice.path to $target" }
}
else {
    if ($mode -eq 'package') {
        Copy-Item $shimFull $copyPath -Force
        Write-Host "copied          : $shimFull -> $copyPath"
    }
    elseif ($mode -eq 'installdir') {
        New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
        $srcHash = (Get-FileHash $shimFull -Algorithm SHA256).Hash
        $dstHash = if (Test-Path $installPath) { (Get-FileHash $installPath -Algorithm SHA256).Hash } else { '' }
        if ($dstHash -ne $srcHash) {
            try { Copy-Item $shimFull $installPath -Force }
            catch {
                $holder = Get-Process -Name 'cohere-voice-shim' -ErrorAction SilentlyContinue |
                    Where-Object { $_.Path -eq $installPath }
                $who = if ($holder) { "PID $($holder.Id -join ', ') is running it" } else { 'another process holds it open' }
                throw "cannot write $installPath - $who. Quit Copilot CLI (or stop that process) and re-run. ($($_.Exception.Message))"
            }
            Write-Host "copied          : $shimFull -> $installPath"
        }
        else {
            Write-Host "up to date      : $installPath"
        }

        if (-not $SkipSelfTest) {
            $probe = Invoke-LaunchProbe $installPath
            if ($probe) {
                throw "launch self-test failed for $installPath ($probe). Defender ASR can refuse a newly built unsigned exe; either exclude just this file (elevated PowerShell):  Add-MpPreference -AttackSurfaceReductionOnlyExclusions '$installPath'  or install where no exclusion is needed:  .\install-voice-shim.ps1 -InRepo"
            }
            Write-Host "launch test     : ok (started, exited 2 on missing config)" -ForegroundColor Green
        }
    }
    else {
        Write-Host "kept            : $shimFull (no copy)"
    }

    if (-not $installed) {
        # BOM-free and newline-free: the CLI trims but a BOM would corrupt the exe name.
        [IO.File]::WriteAllText($pointerPath, $target, (New-Object System.Text.UTF8Encoding($false)))
        @{
            installedAt = (Get-Date).ToString('o')
            copilotVersion = $version
            mode = $mode
            shim = $target
            stock = $stockName
        } | ConvertTo-Json | Set-Content $markerPath -Encoding utf8
        Write-Host "installed       : copilot-voice.path -> $target" -ForegroundColor Green
    }
    else {
        Write-Host "refreshed       : $target" -ForegroundColor Green
    }

    # A copy left behind by a previous mode sits there getting scanned on every Defender
    # pass, unsigned, so remove whichever one this mode does not use. Best effort only:
    # a shim the CLI is still running holds its own exe open, and that must not stop the
    # pointer from being written above.
    foreach ($stale in @(
        @{ Path = $copyPath; Owned = ($mode -eq 'package') },
        @{ Path = $installPath; Owned = ($mode -eq 'installdir') }
    )) {
        if ($stale.Owned -or -not (Test-Path $stale.Path)) { continue }
        try {
            Remove-Item $stale.Path -Force
            Write-Host "removed         : stale copy $($stale.Path)" -ForegroundColor Green
        }
        catch {
            Write-Warning "left $($stale.Path) in place: a running helper still has it open. It is harmless until you rebuild; the next install removes it."
        }
    }
}

if (-not $SkipSettings) {
    $settingsPath = Join-Path $env:USERPROFILE '.copilot\settings.json'
    if (-not (Test-Path $settingsPath)) { throw "settings file not found: $settingsPath" }

    $settings = Get-Content $settingsPath -Raw | ConvertFrom-Json
    $hasVoice = $settings.PSObject.Properties.Name -contains 'voice' -and $settings.voice
    $alreadyOn = $hasVoice -and $settings.voice.enabled -eq $true
    $currentModel = if ($hasVoice) { $settings.voice.selectedModel } else { $null }
    $modelStale = -not [string]::Equals($currentModel, $variantId, [StringComparison]::OrdinalIgnoreCase)

    if ($alreadyOn -and -not $modelStale) {
        Write-Host "settings.json   : voice.enabled already true, model $variantId"
    }
    elseif ($DryRun) {
        if (-not $alreadyOn) { Write-Host "[dry-run] would set voice.enabled = true in $settingsPath" }
        if ($modelStale) { Write-Host "[dry-run] would set voice.selectedModel '$currentModel' -> $variantId" }
    }
    else {
        $backup = "$settingsPath.bak-voice-shim"
        if (-not (Test-Path $backup)) { Copy-Item $settingsPath $backup; Write-Host "backed up settings.json -> settings.json.bak-voice-shim" }

        $voice = [ordered]@{ enabled = $true }
        if ($hasVoice) {
            $settings.voice.PSObject.Properties | ForEach-Object { $voice[$_.Name] = $_.Value }
        }
        $voice['enabled'] = $true
        # A leftover Foundry model (e.g. nemotron-…) makes the CLI advertise and try to
        # download a model the shim cannot serve; point it at the variant we actually expose.
        $voice['selectedModel'] = $variantId

        if ($hasVoice) { $settings.voice = $voice }
        else { $settings | Add-Member -NotePropertyName voice -NotePropertyValue $voice }

        # BOM-free: the CLI reads this as plain UTF-8 JSON and a BOM breaks strict parsers.
        $json = $settings | ConvertTo-Json -Depth 100
        [IO.File]::WriteAllText($settingsPath, $json, (New-Object System.Text.UTF8Encoding($false)))
        if (-not $alreadyOn) { Write-Host "settings.json   : voice.enabled = true" -ForegroundColor Green }
        if ($modelStale) { Write-Host "settings.json   : voice.selectedModel '$currentModel' -> $variantId" -ForegroundColor Green }
    }
}

Write-Host ""
Write-Host "next:"
Write-Host "  1. start the transcribe server:  ..\run-windows.ps1   (or .venv\Scripts\python.exe ..\server.py)"
Write-Host "  2. restart Copilot CLI, then:    /voice on"
Write-Host "  the shim logs to %TEMP%\cohere-voice-shim\shim.log"
Write-Host "  after a CLI update, re-run this script (each version has its own pointer)"
