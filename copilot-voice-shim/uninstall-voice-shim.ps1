<#
.SYNOPSIS
    Restores Copilot CLI's stock voice helper and undoes install-voice-shim.ps1.

.DESCRIPTION
    Scans every installed Copilot CLI version that has a voice helper, puts back
    the pointer saved as copilot-voice.path.stock, deletes the shim exe and its
    marker, and restores ~/.copilot/settings.json from settings.json.bak-voice-shim
    when that backup exists.

.EXAMPLE
    .\uninstall-voice-shim.ps1
    .\uninstall-voice-shim.ps1 -DryRun
#>
[CmdletBinding()]
param(
    [string]$CopilotPkgRoot = "",
    [switch]$KeepSettings,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'

$shimName = 'cohere-voice-shim.exe'

if (-not $CopilotPkgRoot) { $CopilotPkgRoot = Join-Path $env:LOCALAPPDATA 'copilot\pkg\win32-x64' }
if (-not (Test-Path $CopilotPkgRoot)) { throw "Copilot CLI package root not found: $CopilotPkgRoot" }

$restored = 0

Get-ChildItem $CopilotPkgRoot -Directory | Sort-Object Name -Descending | ForEach-Object {
    $prebuilds = Join-Path $_.FullName 'prebuilds\win32-x64'
    $pointerPath = Join-Path $prebuilds 'copilot-voice.path'
    $stockPath = Join-Path $prebuilds 'copilot-voice.path.stock'
    $markerPath = Join-Path $prebuilds 'cohere-voice-shim.install.json'
    $shimPath = Join-Path $prebuilds $shimName

    if (-not (Test-Path $pointerPath)) { return }

    $current = (Get-Content $pointerPath -Raw).Trim()
    # The pointer is either a bare filename (package mode) or the shim's full path.
    $installed = [string]::Equals([IO.Path]::GetFileName($current), $shimName, [StringComparison]::OrdinalIgnoreCase)

    if (-not $installed -and -not (Test-Path $shimPath) -and -not (Test-Path $markerPath)) { return }

    # Installed copies live outside the package folder too (the per-user default).
    $copies = @(Join-Path $prebuilds $shimName)
    if (Test-Path $markerPath) {
        try {
            $marker = Get-Content $markerPath -Raw | ConvertFrom-Json
            if ($marker.shim -and [IO.Path]::IsPathRooted([string]$marker.shim)) { $copies += [string]$marker.shim }
        }
        catch { Write-Warning "unreadable marker $markerPath; removing only the package copy" }
    }
    if (-not (Test-Path $markerPath)) {
        $defaultCopy = Join-Path $env:LOCALAPPDATA "Programs\cohere-transcribe-win\$shimName"
        if (Test-Path $defaultCopy) { $copies += $defaultCopy }
    }
    $copies = $copies | Select-Object -Unique

    Write-Host "version $($_.Name): pointer -> $current"

    if ($installed) {
        if (Test-Path $stockPath) {
            $stock = (Get-Content $stockPath -Raw).Trim()
            if ($DryRun) { Write-Host "[dry-run] would restore pointer -> $stock" }
            else {
                Set-Content $pointerPath $stock -NoNewline -Encoding ascii
                Remove-Item $stockPath -Force
                Write-Host "restored        : copilot-voice.path -> $stock" -ForegroundColor Green
            }
            $restored++
        }
        else {
            Write-Warning "copilot-voice.path points at the shim but no .stock backup exists; restore it by hand"
        }
    }

    foreach ($leftover in @($copies) + @($markerPath)) {
        if (-not (Test-Path $leftover)) { continue }
        if ($DryRun) { Write-Host "[dry-run] would delete $leftover" }
        else {
            try {
                Remove-Item $leftover -Force
                Write-Host "deleted         : $leftover" -ForegroundColor Green
            }
            catch {
                Write-Warning "could not delete $($leftover): a running Copilot CLI still has the helper open. Quit the CLI and delete it by hand."
            }
        }
    }

    # Leave no empty install directory behind when the per-user copy was the only thing in it.
    if (-not $DryRun) {
        foreach ($dir in ($copies | ForEach-Object { Split-Path $_ -Parent } | Select-Object -Unique)) {
            if ($dir -and $dir -ne $prebuilds -and (Test-Path $dir) -and -not (Get-ChildItem $dir -Force)) {
                Remove-Item $dir -Force
                Write-Host "deleted         : empty folder $dir" -ForegroundColor Green
            }
        }
    }
}

if (-not $KeepSettings) {
    $settingsPath = Join-Path $env:USERPROFILE '.copilot\settings.json'
    $backup = "$settingsPath.bak-voice-shim"
    if (Test-Path $backup) {
        if ($DryRun) { Write-Host "[dry-run] would restore $settingsPath from settings.json.bak-voice-shim" }
        else {
            Copy-Item $backup $settingsPath -Force
            Remove-Item $backup -Force
            Write-Host "settings.json   : restored from backup" -ForegroundColor Green
        }
    }
    else {
        Write-Host "settings.json   : no voice-shim backup found, left untouched"
    }
}

if ($restored -eq 0 -and -not $DryRun) { Write-Host "nothing was installed (or already uninstalled)" }
