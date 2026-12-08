<#
.SYNOPSIS
    Points Copilot CLI's voice helper at cohere-voice-shim, so /voice transcribes
    with the local Cohere server instead of Foundry Local.

.DESCRIPTION
    Copilot CLI spawns its voice helper found via
        %LOCALAPPDATA%\copilot\pkg\win32-x64\<version>\prebuilds\win32-x64\copilot-voice.path
    which holds nothing but an exe filename in that same folder. This script
    copies the shim there, backs up the stock filename and flips the pointer.

    Also enables voice in ~/.copilot/settings.json (backed up once).

    A Copilot CLI update installs a new <version> folder and resets everything,
    so re-run this after upgrading. uninstall-voice-shim.ps1 reverses it.

.EXAMPLE
    .\install-voice-shim.ps1
    .\install-voice-shim.ps1 -DryRun
#>
[CmdletBinding()]
param(
    [string]$ShimExe = "",
    [string]$CopilotPkgRoot = "",
    [switch]$SkipSettings,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'

$shimName = 'cohere-voice-shim.exe'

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

Write-Host "copilot version : $version"
Write-Host "helper folder   : $prebuilds"
Write-Host "pointer now     : $current"

if ($current -ne $shimName) {
    if (-not (Test-Path $stockPath)) {
        if ($DryRun) { Write-Host "[dry-run] would back up pointer to $stockPath" }
        else { Copy-Item $pointerPath $stockPath; Write-Host "backed up stock pointer -> copilot-voice.path.stock ($current)" }
    }
}
else {
    Write-Host "already installed: copilot-voice.path -> $shimName" -ForegroundColor Green
}

$stockName = if (Test-Path $stockPath) { (Get-Content $stockPath -Raw).Trim() } else { $current }

if ($DryRun) {
    Write-Host "[dry-run] would copy $ShimExe -> $prebuilds\$shimName"
    if ($current -ne $shimName) { Write-Host "[dry-run] would set copilot-voice.path to $shimName" }
}
else {
    Copy-Item $ShimExe (Join-Path $prebuilds $shimName) -Force
    if ($current -ne $shimName) {
        Set-Content $pointerPath $shimName -NoNewline -Encoding ascii
        @{
            installedAt = (Get-Date).ToString('o')
            copilotVersion = $version
            shim = $shimName
            stock = $stockName
        } | ConvertTo-Json | Set-Content $markerPath -Encoding utf8
        Write-Host "installed       : copilot-voice.path -> $shimName" -ForegroundColor Green
    }
    else {
        Write-Host "refreshed       : $(Join-Path $prebuilds $shimName)" -ForegroundColor Green
    }
}

if (-not $SkipSettings) {
    $settingsPath = Join-Path $env:USERPROFILE '.copilot\settings.json'
    if (-not (Test-Path $settingsPath)) { throw "settings file not found: $settingsPath" }

    $settings = Get-Content $settingsPath -Raw | ConvertFrom-Json
    $alreadyOn = $settings.PSObject.Properties.Name -contains 'voice' -and $settings.voice -and $settings.voice.enabled -eq $true

    if ($alreadyOn) {
        Write-Host "settings.json   : voice.enabled already true"
    }
    elseif ($DryRun) {
        Write-Host "[dry-run] would set voice.enabled = true in $settingsPath"
    }
    else {
        $backup = "$settingsPath.bak-voice-shim"
        if (-not (Test-Path $backup)) { Copy-Item $settingsPath $backup; Write-Host "backed up settings.json -> settings.json.bak-voice-shim" }

        $voice = [ordered]@{ enabled = $true }
        if ($settings.PSObject.Properties.Name -contains 'voice' -and $settings.voice) {
            $settings.voice.PSObject.Properties | ForEach-Object { $voice[$_.Name] = $_.Value }
            $voice['enabled'] = $true
        }

        if ($settings.PSObject.Properties.Name -contains 'voice') { $settings.voice = $voice }
        else { $settings | Add-Member -NotePropertyName voice -NotePropertyValue $voice }

        $settings | ConvertTo-Json -Depth 100 | Set-Content $settingsPath -Encoding utf8
        Write-Host "settings.json   : voice.enabled = true" -ForegroundColor Green
    }
}

Write-Host ""
Write-Host "next:"
Write-Host "  1. start the transcribe server:  ..\run-windows.ps1   (or .venv\Scripts\python.exe ..\server.py)"
Write-Host "  2. restart Copilot CLI, then:    /voice on"
Write-Host "  the shim logs to %TEMP%\cohere-voice-shim\shim.log"
