<#
.SYNOPSIS
    Points Copilot CLI's voice helper at cohere-voice-shim, so /voice transcribes
    with the local Cohere server instead of Foundry Local.

.DESCRIPTION
    Copilot CLI spawns its voice helper found via
        %LOCALAPPDATA%\copilot\pkg\win32-x64\<version>\prebuilds\win32-x64\copilot-voice.path
    The stock pointer holds nothing but an exe filename in that same folder.

    This script backs up the stock filename and writes the shim into the
    pointer. By default it writes the shim's FULL PATH and leaves the shim where
    it was built, because Defender's ASR rule "Use advanced protection against
    ransomware" (C1DB55AB-C21A-4637-BB3F-A12568109D35) intermittently refuses to
    start a freshly built, unsigned exe from the package folder -- the CLI then
    reports "Voice connection closed". An absolute path works: the CLI resolves
    the pointer through PathBuf::join, where an absolute value replaces the
    package folder. -CopyToPackage restores the old copy-into-package behaviour
    for machines whose package folder is excluded from ASR.

    Also enables voice in ~/.copilot/settings.json (backed up once).

    A Copilot CLI update installs a new <version> folder and resets everything,
    so re-run this after upgrading. uninstall-voice-shim.ps1 reverses it.

.EXAMPLE
    .\install-voice-shim.ps1
    .\install-voice-shim.ps1 -DryRun
    .\install-voice-shim.ps1 -CopyToPackage   # only if the package folder is ASR-excluded
#>
[CmdletBinding()]
param(
    [string]$ShimExe = "",
    [string]$CopilotPkgRoot = "",
    [switch]$CopyToPackage,
    [switch]$SkipSettings,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'

$shimName = 'cohere-voice-shim.exe'
# Must match VariantId in Program.cs; the CLI echoes it back in Connect.
$variantId = 'cohere-transcribe-nano:cpu:1'

if (-not $ShimExe) { $ShimExe = Join-Path $PSScriptRoot "out\$shimName" }
if (-not $CopilotPkgRoot) { $CopilotPkgRoot = Join-Path $env:LOCALAPPDATA 'copilot\pkg\win32-x64' }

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
# The default writes an absolute path. The CLI joins the pointer onto the package
# folder, and Rust's PathBuf::join discards the base for an absolute path, so the
# exe runs from wherever it was built (an ASR-excluded folder on this machine).
$target = if ($CopyToPackage) { $shimName } else { $shimFull }
$modeText = if ($CopyToPackage) { "copy into package folder ($copyPath)" } else { "absolute path ($shimFull)" }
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

if ($DryRun) {
    if ($CopyToPackage) { Write-Host "[dry-run] would copy $shimFull -> $copyPath" }
    else { Write-Host "[dry-run] would leave the shim at $shimFull" }
    if (-not $installed) { Write-Host "[dry-run] would set copilot-voice.path to $target" }
}
else {
    if ($CopyToPackage) {
        Copy-Item $shimFull $copyPath -Force
    }
    elseif (Test-Path $copyPath) {
        # An unused unsigned exe in the package folder keeps triggering Defender scans.
        Remove-Item $copyPath -Force
        Write-Host "removed         : stale copy $copyPath" -ForegroundColor Green
    }

    if (-not $installed) {
        # BOM-free and newline-free: the CLI trims but a BOM would corrupt the exe name.
        [IO.File]::WriteAllText($pointerPath, $target, (New-Object System.Text.UTF8Encoding($false)))
        @{
            installedAt = (Get-Date).ToString('o')
            copilotVersion = $version
            mode = $(if ($CopyToPackage) { 'package' } else { 'absolute' })
            shim = $target
            stock = $stockName
        } | ConvertTo-Json | Set-Content $markerPath -Encoding utf8
        Write-Host "installed       : copilot-voice.path -> $target" -ForegroundColor Green
    }
    else {
        Write-Host "refreshed       : $target" -ForegroundColor Green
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
