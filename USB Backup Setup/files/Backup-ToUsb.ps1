<#
.SYNOPSIS
    Backs up the configured source folder to EVERY plugged-in USB drive that
    belongs to this install's backup set - identified by a marker file with a
    GUID, not by drive letter, since drive letters are not stable.

.DESCRIPTION
    Installed by Install-UsbBackup.ps1 and launched by a Scheduled Task (when a
    drive is plugged in, at sign-in, and three times a day), by the desktop
    icon's "Back up now" button, or by Backup-Now.cmd.

    Several drives can belong to one backup set (they all carry the same set
    ID in their marker), so a person can use two or more drives
    interchangeably. Each drive is independent: its own copy, its own previous
    versions, its own state. Whichever drives are plugged in get updated.

    This script only starts the work. Finding the drives and all copying is
    done by BackupCore.ps1, which is built so that nothing on the PC can ever
    be changed (see its header): the PC's folder is only read; everything is
    written inside each drive's RIT-Backup folder; nothing is ever deleted.
    Only new or changed files are copied (the PC is the source of truth), and
    the copy that a changed file replaces is first kept as its "previous
    version" in RIT-Backup\<PC>\_Previous Versions.

    If no connected drive belongs to the set (e.g. someone plugged in an
    unrelated USB stick, or the drives are not in at a scheduled run), this
    exits quietly and does nothing.

    Exit codes: 0 = ok / nothing to do, 1 = a failure (on any drive),
    2 = another backup is already running.

    The log and status file live in the SIGNED-IN USER's profile
    (%LOCALAPPDATA%\RIT-UsbBackup): the task runs as that user without admin
    rights, and the ProgramData install folder is admin-write-only.
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = "$env:ProgramData\RIT-UsbBackup\config.json",
    # Seconds to wait before scanning drives, so a just-inserted USB drive has
    # time to finish mounting and get a drive letter assigned.
    [int]$SettleSeconds = 6,
    # No popup at the end (the desktop icon's "Back up now" shows its own message). The popup memory is still updated.
    [switch]$NoToast
)

$ErrorActionPreference = 'Stop'
$EngineVersion = '2026-12-03.1'   # same stamp as Install-UsbBackup.ps1's $PackageVersion

try {
    . (Join-Path $PSScriptRoot 'BackupCore.ps1')
    Initialize-BackupCore -UserDataDir (Join-Path $env:LOCALAPPDATA 'RIT-UsbBackup')
} catch {
    exit 1   # no safety core = no backup (never run without the guard)
}

function Send-BackupNotification {
    # Tells the person "finished" / "problem" / "working again" - when BackupCore's rules say so. Never lets a notification
    # problem affect the backup or its exit code.
    param($Results)
    try {
        $plan = Get-ToastPlan -Results $Results -Previous (Read-NotifyState)
        Save-NotifyState $plan.State                       # remembered BEFORE showing, so a crash in the popup can't repeat it
        if ($NoToast -or $plan.Kind -eq 'none') { return }
        $strings = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'strings.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        $lang = 'en'
        try {
            $saved = (Get-Content -LiteralPath (Join-Path $env:LOCALAPPDATA 'RIT-UsbBackup\settings.json') -Raw -Encoding UTF8 | ConvertFrom-Json).Lang
            if ($saved -eq 'en' -or $saved -eq 'he') { $lang = $saved } elseif ((Get-UICulture).Name -like 'he*') { $lang = 'he' }
        } catch { if ((Get-UICulture).Name -like 'he*') { $lang = 'he' } }
        $text = Get-ToastText -Plan $plan -S $strings.$lang -Lrm ([string][char]0x200E)
        if (-not $text) { return }
        . (Join-Path $PSScriptRoot 'Show-Toast.ps1')
        Show-BackupToast -Title $text.Title -Body $text.Body
        Write-BackupLog "Notification shown: $($plan.Kind)"
    } catch {
        Write-BackupLog "Could not show the notification: $($_.Exception.Message)"
    }
}

# The arrival event can fire more than once for a single physical insertion
# (once per sub-device enumerated) - make sure only one backup runs at a time.
$mutex = New-Object System.Threading.Mutex($false, 'Global\RIT-UsbBackup-Run')
if (-not $mutex.WaitOne(0)) {
    exit 2
}

# Everything that can change files happens inside this block, with the lock held. The popup comes AFTER the lock is
# released (below), so a notification can never delay or block a backup.
$exitCode = 1
$notifyResults = $null
try {
    if (-not (Test-Path $ConfigPath)) {
        Write-BackupLog "ERROR: config not found at $ConfigPath - is the tool installed? Run Install-UsbBackup.ps1."
        Write-BackupStatus $false 'Backup is not set up on this PC.' ''
        $exitCode = 1
    } else {
        $config = Get-Content $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json

        if ($SettleSeconds -gt 0) {
            Start-Sleep -Seconds $SettleSeconds
        }

        Write-BackupLog "Starting backup run (v$EngineVersion)"
        $set = Invoke-BackupSet -SourcePath $config.SourcePath -BackupId $config.BackupId -ComputerName $config.ComputerName -Version $EngineVersion -ExcludeFolders @($config.ExcludeFolders)

        if ($set.Found -eq 0) {
            Write-BackupLog 'No connected drive belongs to this backup set - nothing to do.'
            $exitCode = 0
        } else {
            $notifyResults = @($set.Results)
            $exitCode = [int](-not $set.AllOk)
        }
    }
}
catch {
    Write-BackupLog "ERROR: $($_.Exception.Message)"
    Write-BackupStatus $false $_.Exception.Message ''
    $notifyResults = @([pscustomobject]@{ Drive = ''; DriveId = 'engine'; Ok = $false; RobocopyCode = $null })
    $exitCode = 1
}
finally {
    $mutex.ReleaseMutex() | Out-Null
}

# The lock is free: tell the person (never affects the backup or the exit code).
if ($null -ne $notifyResults) { Send-BackupNotification $notifyResults }
exit $exitCode
