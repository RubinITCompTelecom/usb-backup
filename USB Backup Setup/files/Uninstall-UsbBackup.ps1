<#
.SYNOPSIS
    Removes the RIT USB Backup scheduled task, desktop icon, and installed
    engine/config/log from this PC. Does NOT touch anything already backed up on
    the USB drives, and by default does NOT touch the drives' marker files (so
    re-running Install-UsbBackup.ps1 later with the same drives rejoins the same
    backup set).

.PARAMETER TaskName
    Name of the Scheduled Task to remove. Defaults to "RIT USB Backup".

.PARAMETER InstallDir
    Where the backup engine + config were installed. Defaults to
    C:\ProgramData\RIT-UsbBackup.

.PARAMETER RemoveMarker
    One or more currently-connected drive letters (e.g. -RemoveMarker E: or
    -RemoveMarker "E:,F:"). Removes THIS PC's backup set from each drive's
    marker. If another PC's backup set also uses the drive, the marker is kept
    for it (only this PC's ID is taken out); the marker is deleted only when
    nothing else uses the drive. Off by default - existing backups on the drive
    are left alone either way.
#>
[CmdletBinding()]
param(
    [string]$TaskName = 'RIT USB Backup',
    [string]$InstallDir = "$env:ProgramData\RIT-UsbBackup",
    [string]$RemoveMarker
)

$ErrorActionPreference = 'Stop'

$currentId = [Security.Principal.WindowsIdentity]::GetCurrent()
$currentPrincipal = New-Object Security.Principal.WindowsPrincipal($currentId)
if (-not $currentPrincipal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host 'Requesting Administrator...'
    $scriptPath = $MyInvocation.MyCommand.Path
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$scriptPath`"")
    if ($RemoveMarker) { $argList += @('-RemoveMarker', "`"$RemoveMarker`"") }
    Start-Process -FilePath 'powershell.exe' -ArgumentList $argList -Verb RunAs
    exit
}

# which backup set this PC uses - read BEFORE the install folder is removed (needed to unpair drives safely)
$thisSetId = $null
$cfgPath = Join-Path $InstallDir 'config.json'
if (Test-Path $cfgPath) { try { $thisSetId = [string](Get-Content $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json).BackupId } catch { } }

if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    Write-Host "Removed scheduled task '$TaskName'."
} else {
    Write-Host "No scheduled task named '$TaskName' found."
}

# desktop icon(s) of the signed-in user (named in strings.json, English and Hebrew)
$stringsPath = @((Join-Path $PSScriptRoot 'strings.json'), (Join-Path $InstallDir 'strings.json')) | Where-Object { Test-Path $_ } | Select-Object -First 1
if ($stringsPath) {
    $strings = Get-Content $stringsPath -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($l in 'en', 'he') {
        $lnk = Join-Path ([Environment]::GetFolderPath('Desktop')) ($strings.$l.shortcutName + '.lnk')
        if (Test-Path -LiteralPath $lnk) { Remove-Item -LiteralPath $lnk -Force; Write-Host "Removed desktop icon $lnk." }
    }
}

if (Test-Path $InstallDir) {
    Remove-Item -Path $InstallDir -Recurse -Force
    Write-Host "Removed $InstallDir."
}

# per-user log + status written by the backup engine
$userDir = Join-Path $env:LOCALAPPDATA 'RIT-UsbBackup'
if (Test-Path $userDir) {
    Remove-Item -Path $userDir -Recurse -Force
    Write-Host "Removed $userDir."
}

if ($RemoveMarker) {
    foreach ($raw in ($RemoveMarker -split '[,;\s]+' | Where-Object { $_ })) {
        $letter = $raw.Trim().TrimEnd('\')
        if ($letter -match '^[A-Za-z]$') { $letter += ':' }
        $markerDir = Join-Path "$letter\" '.rit-backup'
        $markerFile = Join-Path $markerDir 'marker.json'
        if (-not (Test-Path $markerFile)) { Write-Host "No marker found on $letter."; continue }
        if (-not $thisSetId) {
            Write-Host "Could not tell which backup set this PC used (its config was already gone) - the marker on $letter was left alone."
            continue
        }
        $m = Get-Content $markerFile -Raw | ConvertFrom-Json
        $ids = @(@($m.BackupIds) + @($m.BackupId) | Where-Object { $_ } | ForEach-Object { [string]$_ } | Select-Object -Unique)
        $remaining = @($ids | Where-Object { $_ -ne $thisSetId })
        if ($remaining.Count -eq 0) {
            Remove-Item -Path $markerDir -Recurse -Force
            Write-Host "Removed the pairing marker from $letter (no other backup set used it)."
        } else {
            ([ordered]@{
                BackupId     = [string]$remaining[0]
                BackupIds    = @($remaining)
                DriveId      = [string]$m.DriveId
                ComputerName = [string]$m.ComputerName
                CreatedUtc   = [string]$m.CreatedUtc
            } | ConvertTo-Json -Depth 4) | Set-Content -Path $markerFile -Encoding UTF8
            Write-Host "Took this PC's backup set off $letter. The drive still belongs to $($remaining.Count) other backup set(s), so its marker was kept."
        }
    }
}

Write-Host ''
Write-Host 'Backed-up files already on the USB drives were left untouched.'
