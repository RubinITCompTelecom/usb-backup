<#
.SYNOPSIS
    Sets up automatic USB backup on this PC. Opens a simple window (English or
    Hebrew) where the user picks a folder and a USB drive; the USB drive is
    paired by a marker file (not its drive letter). A Scheduled Task then runs
    the backup when the drive is plugged in, at sign-in, and three times a day (for
    drives that stay plugged in). A desktop icon opens a small window with
    "Back up now" and "Change folder or drive".

.DESCRIPTION
    Two parts, one file:
      - the WINDOWS run as the signed-in user (so the folder picker, Documents,
        Desktop etc. are that user's own, even when OneDrive redirects them);
      - the SETUP step (-Apply) is launched elevated and does the admin-only
        work: marker on the drive, config, event log, Scheduled Task.

    Run with no parameters for the setup window. Give BOTH -SourcePath and
    -UsbDriveLetter for a no-window technician install. -Manage opens the
    desktop icon's window (what the shortcut runs).

.PARAMETER SourcePath
    Folder to back up. With -UsbDriveLetter, skips the window.

.PARAMETER UsbDriveLetter
    Drive letter of the USB drive to pair, e.g. E or E: . With -SourcePath,
    skips the window.

.PARAMETER Lang
    'en' or 'he'. Default: Hebrew when Windows is set to Hebrew, else English.
    The user can switch with the button in the window either way.

.PARAMETER DailyAt
    Times of the scheduled backups, for drives that stay plugged in (comma
    separated, 24h). Default "00:30,12:30,18:30" (12:30 AM, 12:30 PM, 6:30 PM,
    from the first testers). If the PC was off/asleep at one of those times the
    task runs as soon as it can.

.PARAMETER Manage
    Open the "Back up now / Change folder or drive" window instead of setup.

.PARAMETER TaskName
    Name of the Scheduled Task. Default "RIT USB Backup".

.PARAMETER InstallDir
    Where the engine + config are installed. Default C:\ProgramData\RIT-UsbBackup.

.PARAMETER PreviewPath
    Testing only: render the window to this PNG file instead of showing it.

.EXAMPLE
    .\Install-UsbBackup.ps1
.EXAMPLE
    .\Install-UsbBackup.ps1 -SourcePath "C:\Users\Someone\Documents" -UsbDriveLetter E
#>
[CmdletBinding()]
param(
    [string]$SourcePath,
    [string]$UsbDriveLetter,
    [ValidateSet('en', 'he')][string]$Lang,
    [string]$DailyAt = '00:30,12:30,18:30',
    [switch]$Manage,
    [string]$TaskName = 'RIT USB Backup',
    [string]$InstallDir = "$env:ProgramData\RIT-UsbBackup",
    [string]$PreviewPath,
    # Names of top-level folders inside -SourcePath that are NOT backed up, separated by | (e.g. "Videos|Music").
    [string]$ExcludeFolders = '',
    # ---- internal: the elevated setup step the window launches ----
    [switch]$Apply,
    [string]$TaskUser,
    [string]$ResultFile
)

$ErrorActionPreference = 'Stop'
$ScriptPath = $MyInvocation.MyCommand.Path
$PackageVersion = '2026-12-01.1'   # bump on every shipped change; recorded in config.json and the backup log
$InstalledScript = Join-Path $InstallDir 'Install-UsbBackup.ps1'
$InstalledEngine = Join-Path $InstallDir 'Backup-ToUsb.ps1'
$UserDataDir = Join-Path $env:LOCALAPPDATA 'RIT-UsbBackup'
. (Join-Path $PSScriptRoot 'BackupCore.ps1')   # only function definitions: Find-BackupDrives, Test-SkipFolderName, ... (the setup step and the windows never write through the core)

function Format-DriveLetter([string]$Value) {
    $v = "$Value".Trim().TrimEnd('\')
    if ($v -match '^[A-Za-z]$') { $v += ':' }
    return $v.ToUpper()
}

# "00:30,12:30,18:30" (or an old single value like "12:30") -> validated 24h times.
function Get-DailyTimes([string]$Value) {
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $out = @()
    foreach ($p in ("$Value" -split '[,;\s]+')) {
        if (-not $p) { continue }
        $d = [datetime]::MinValue
        if ([datetime]::TryParseExact($p, [string[]]@('H:mm', 'HH:mm'), $inv, [Globalization.DateTimeStyles]::None, [ref]$d)) {
            $out += $d.ToString('HH:mm', $inv)
        } else {
            throw "Not a time like 12:30 : '$p'"
        }
    }
    if ($out.Count -eq 0) { $out = @('00:30', '12:30', '18:30') }
    return , @($out | Select-Object -Unique)
}

# Times as shown to the user: English "12:30 AM, 12:30 PM and 6:30 PM", Hebrew 24h with the Hebrew word for "and" before the last time.
function Format-DailyTimes([string[]]$Times, [string]$Language) {
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $parts = @(foreach ($t in $Times) {
        $d = [datetime]::ParseExact($t, 'HH:mm', $inv)
        if ($Language -eq 'he') { $d.ToString('HH:mm', $inv) } else { $d.ToString('h:mm tt', $inv) }
    })
    if ($parts.Count -le 1) { $text = ($parts -join '') }
    else {
        $head = ($parts[0..($parts.Count - 2)] -join ', ')
        $text = if ($Language -eq 'he') { "$head $([char]0x05D5)-$($parts[-1])" } else { "$head and $($parts[-1])" }
    }
    if ($Language -eq 'he') { $text += [string][char]0x200F }   # keeps the full stop on the correct side
    return $text
}

# --------------------------------------------------------------------------
#  Setup step (admin). Returns @{ ok = $true/$false; error = '...' }
# --------------------------------------------------------------------------

# Pure function (no disk access; unit-tested): the marker a drive should carry after it joins the backup set $SetId.
# It only ever ADDS. An ID already on the drive (for example another PC's backup set) is never removed or overwritten,
# so adding a drive here can never break a backup that something else already has on that drive.
function Merge-MarkerIds {
    param($Existing, [string]$SetId, [string]$ComputerName)
    $ids = @()
    if ($Existing) {
        $ids = @(@($Existing.BackupIds) | Where-Object { $_ } | ForEach-Object { [string]$_ })
        if ($Existing.BackupId -and ($ids -notcontains [string]$Existing.BackupId)) { $ids = @([string]$Existing.BackupId) + $ids }
    }
    if ($ids -notcontains $SetId) { $ids += $SetId }
    return [ordered]@{
        BackupId     = [string]$ids[0]          # first ID kept in the old field so older engines still read it
        BackupIds    = @($ids)
        DriveId      = $(if ($Existing -and $Existing.DriveId) { [string]$Existing.DriveId } else { [guid]::NewGuid().ToString() })
        ComputerName = $(if ($Existing -and $Existing.ComputerName) { [string]$Existing.ComputerName } else { $ComputerName })
        CreatedUtc   = $(if ($Existing -and $Existing.CreatedUtc) { [string]$Existing.CreatedUtc } else { (Get-Date).ToUniversalTime().ToString('o') })
    }
}

function Invoke-Setup {
    # $Letters = one or more drive letters, comma separated ("E:" or "E:,F:"). All of them join one backup set.
    param([string]$Source, [string]$Letters, [string]$RunAsUser, [string]$Exclude = '')

    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Administrator rights are required for this step.'
    }

    $Source = "$Source".Trim().TrimEnd('\')
    if (-not $Source -or -not (Test-Path -LiteralPath $Source -PathType Container)) { throw "Source folder not found: $Source" }
    if ($Source -match '^[A-Za-z]:$') { throw 'Please choose a folder, not a whole drive.' }
    # folders to skip: plain top-level folder NAMES only (the engine checks again on every run)
    $skipList = @("$Exclude" -split '\|' | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -Unique)
    foreach ($n in $skipList) { if (-not (Test-SkipFolderName $n)) { throw "Not a usable folder name to skip: $n" } }

    $letterList = @("$Letters" -split '[,;\s]+' | Where-Object { $_ } | ForEach-Object { Format-DriveLetter $_ } | Select-Object -Unique)
    if ($letterList.Count -eq 0) { throw 'No USB drive was chosen.' }
    foreach ($Letter in $letterList) {
        if ($Letter -notmatch '^[A-Za-z]:$') { throw "Not a drive letter: $Letter" }
        if ($Letter -eq $env:SystemDrive) { throw "$Letter is the system drive - it can't be a backup target." }
        if (-not (Test-Path "$Letter\")) { throw "Drive $Letter is not accessible - is it plugged in?" }
        if ($Source -like "$Letter\*") { throw "The folder to back up is on the backup drive $Letter itself." }
    }
    if (-not $RunAsUser) { $RunAsUser = "$env:USERDOMAIN\$env:USERNAME" }

    # ---- which backup set? an existing install keeps its set; a drive that already has one lends it; else a new one ----
    $cfgPath = Join-Path $InstallDir 'config.json'
    $oldCfg = $null
    if (Test-Path $cfgPath) { try { $oldCfg = Get-Content $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { } }
    $existingMarkers = @{}
    foreach ($Letter in $letterList) {
        $mp = Join-Path "$Letter\" '.rit-backup\marker.json'
        if (Test-Path -LiteralPath $mp) { try { $existingMarkers[$Letter] = (Get-Content -LiteralPath $mp -Raw | ConvertFrom-Json) } catch { } }
    }
    $backupId = $null
    if ($oldCfg -and $oldCfg.BackupId) { $backupId = [string]$oldCfg.BackupId }
    if (-not $backupId) {
        foreach ($Letter in $letterList) { $m = $existingMarkers[$Letter]; if ($m -and $m.BackupId) { $backupId = [string]$m.BackupId; break } }
    }
    if (-not $backupId) { $backupId = [guid]::NewGuid().ToString() }

    # ---- marker file on each drive: how the backup finds it later, whatever letter it gets ----
    $newDrives = @()
    foreach ($Letter in $letterList) {
        $markerDir = Join-Path "$Letter\" '.rit-backup'
        $marker = Merge-MarkerIds -Existing $existingMarkers[$Letter] -SetId $backupId -ComputerName $env:COMPUTERNAME
        New-Item -ItemType Directory -Path $markerDir -Force | Out-Null
        ($marker | ConvertTo-Json -Depth 4) | Set-Content -Path (Join-Path $markerDir 'marker.json') -Encoding UTF8
        (Get-Item $markerDir -Force).Attributes = 'Hidden'
        $label = (Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$Letter'").VolumeName
        $newDrives += [ordered]@{ DriveId = $marker.DriveId; Name = "$label"; AddedUtc = (Get-Date).ToUniversalTime().ToString('o') }
    }

    # ---- the drives of this set, remembered by name for the desktop icon (accumulates: drives are only ever added) ----
    $drives = @()
    if ($oldCfg -and $oldCfg.Drives) {
        $drives = @($oldCfg.Drives | ForEach-Object { [ordered]@{ DriveId = [string]$_.DriveId; Name = [string]$_.Name; AddedUtc = [string]$_.AddedUtc } })
    } elseif ($oldCfg -and $oldCfg.DriveName) {
        $drives = @([ordered]@{ DriveId = ''; Name = [string]$oldCfg.DriveName; AddedUtc = [string]$oldCfg.InstalledUtc })   # older single-drive install
    }
    foreach ($nd in $newDrives) {
        $drives = @($drives | Where-Object { -not ($_.DriveId -eq $nd.DriveId -or ((-not $_.DriveId) -and $_.Name -eq $nd.Name)) })
        $drives += $nd
    }

    # ---- engine, window script, strings + config on this PC (admin-write-only folder) ----
    New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
    foreach ($f in 'Backup-ToUsb.ps1', 'BackupCore.ps1', 'Show-Toast.ps1', 'Install-UsbBackup.ps1', 'strings.json') {
        $from = Join-Path $PSScriptRoot $f
        $to = Join-Path $InstallDir $f
        if ((Resolve-Path $from).Path -ne (Resolve-Path $to -ErrorAction SilentlyContinue).Path) {
            Copy-Item -Path $from -Destination $to -Force
        }
    }
    ([ordered]@{
        SourcePath   = $Source
        ExcludeFolders = @($skipList)
        BackupId     = $backupId
        Drives       = @($drives)
        DailyAt      = ((Get-DailyTimes $DailyAt) -join ',')
        Version      = $PackageVersion
        ComputerName = $env:COMPUTERNAME
        InstalledUtc = (Get-Date).ToUniversalTime().ToString('o')
    } | ConvertTo-Json -Depth 5) | Set-Content -Path (Join-Path $InstallDir 'config.json') -Encoding UTF8

    # ---- the device-arrival event log the trigger reads is OFF by default ----
    & wevtutil.exe set-log 'Microsoft-Windows-DriverFrameworks-UserMode/Operational' /e:true | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Could not enable the Windows device event log.' }

    # ---- scheduled task ----
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
        -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$InstalledEngine`""

    # 1) the drive is plugged in (Event ID 2003 = a device has started)
    $triggerClass = Get-CimClass -ClassName MSFT_TaskEventTrigger -Namespace Root/Microsoft/Windows/TaskScheduler
    $onPlugIn = New-CimInstance -CimClass $triggerClass -ClientOnly
    $onPlugIn.Subscription = @'
<QueryList><Query Id="0" Path="Microsoft-Windows-DriverFrameworks-UserMode/Operational"><Select Path="Microsoft-Windows-DriverFrameworks-UserMode/Operational">*[System[Provider[@Name='Microsoft-Windows-DriverFrameworks-UserMode'] and EventID=2003]]</Select></Query></QueryList>
'@
    $onPlugIn.Enabled = $true
    # 2) several times a day, for people who leave the drive plugged in (a plug-in event never fires for them)
    $dailyTriggers = @(foreach ($t in (Get-DailyTimes $DailyAt)) { New-ScheduledTaskTrigger -Daily -At $t })
    # 3) at sign-in, for a drive that was already in when the PC started
    $atLogon = New-ScheduledTaskTrigger -AtLogOn -User $RunAsUser
    $atLogon.Delay = 'PT2M'

    $principal = New-ScheduledTaskPrincipal -UserId $RunAsUser -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 3) -StartWhenAvailable
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    }
    $triggers = @($onPlugIn) + $dailyTriggers + @($atLogon)
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $triggers `
        -Principal $principal -Settings $settings | Out-Null

    return @{ ok = $true; backupId = $backupId; drives = $newDrives.Count }
}

# Launch the setup step elevated and wait for it. $PumpUi keeps a window responsive.
function Invoke-ElevatedSetup {
    param([string]$Source, [string]$Letters, [switch]$PumpUi, [string]$Exclude = '')   # $Letters: "E:" or "E:,F:"; $Exclude: "Videos|Music"

    $resultFile = Join-Path $env:TEMP ('rit-usbbackup-{0}.json' -f [guid]::NewGuid())
    $argList = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden',
        '-File', "`"$ScriptPath`"", '-Apply',
        '-SourcePath', "`"$Source`"",
        '-UsbDriveLetter', "`"$Letters`"",
        '-ExcludeFolders', "`"$Exclude`"",
        '-TaskUser', "`"$env:USERDOMAIN\$env:USERNAME`"",
        '-ResultFile', "`"$resultFile`"",
        '-TaskName', "`"$TaskName`"",
        '-InstallDir', "`"$InstallDir`"",
        '-DailyAt', $DailyAt
    )
    try {
        $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $argList -Verb RunAs -WindowStyle Hidden -PassThru
    } catch {
        # the user clicked "No" on the Windows permission prompt
        return @{ ok = $false; denied = $true; error = $_.Exception.Message }
    }
    while (-not $p.HasExited) {
        if ($PumpUi) { [System.Windows.Forms.Application]::DoEvents() }
        Start-Sleep -Milliseconds 100
    }
    if (Test-Path $resultFile) {
        $r = Get-Content $resultFile -Raw -Encoding UTF8 | ConvertFrom-Json
        Remove-Item $resultFile -Force -ErrorAction SilentlyContinue
        return @{ ok = [bool]$r.ok; error = $r.error; backupId = $r.backupId }
    }
    return @{ ok = $false; error = "The setup step ended without a result (exit code $($p.ExitCode))." }
}

# --------------------------------------------------------------------------
#  Elevated worker mode (launched by the window / technician path)
# --------------------------------------------------------------------------
if ($Apply) {
    try {
        $r = Invoke-Setup -Source $SourcePath -Letters $UsbDriveLetter -RunAsUser $TaskUser -Exclude $ExcludeFolders
    } catch {
        $r = @{ ok = $false; error = $_.Exception.Message }
    }
    if ($ResultFile) { ($r | ConvertTo-Json) | Set-Content -Path $ResultFile -Encoding UTF8 }
    exit ([int](-not $r.ok))
}

# --------------------------------------------------------------------------
#  Technician path: both values given, no window
# --------------------------------------------------------------------------
if ($SourcePath -and $UsbDriveLetter -and -not $Manage) {
    Write-Host 'Setting up USB backup (Windows may ask for permission)...'
    $r = Invoke-ElevatedSetup -Source $SourcePath.Trim().TrimEnd('\') -Letters $UsbDriveLetter -Exclude $ExcludeFolders
    if ($r.ok) {
        Write-Host "Done. '$SourcePath' backs up to $UsbDriveLetter (each drive that is plugged in), and daily at $((Get-DailyTimes $DailyAt) -join ', '). (BackupId $($r.backupId))"
        exit 0
    }
    Write-Host "FAILED: $($r.error)" -ForegroundColor Red
    exit 1
}

# --------------------------------------------------------------------------
#  The windows
# --------------------------------------------------------------------------
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$Strings = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'strings.json') -Raw -Encoding UTF8 | ConvertFrom-Json
# Invisible direction marks: keep "(E:)" and "12:30." from scrambling inside Hebrew (right-to-left) text.
$LRM = [string][char]0x200E
$RLM = [string][char]0x200F

function Get-UsbDrives {
    # Only drives on the USB bus, so an internal second hard disk is never offered.
    $usbLetters = @()
    try {
        $usbLetters = @(Get-Disk | Where-Object { $_.BusType -eq 'USB' } | Get-Partition |
            Where-Object { $_.DriveLetter } | ForEach-Object { "$($_.DriveLetter):" })
    } catch { $usbLetters = @() }
    $disks = Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=2 OR DriveType=3' |
        Where-Object { $_.DeviceID -ne $env:SystemDrive -and $_.Size -ge 100MB }   # skips tiny boot partitions (e.g. UEFI_NTFS)
    if ($usbLetters.Count -gt 0) { $disks = $disks | Where-Object { $usbLetters -contains $_.DeviceID } }
    else { $disks = $disks | Where-Object { $_.DriveType -eq 2 } }
    foreach ($d in $disks) {
        [pscustomobject]@{ Letter = $d.DeviceID; Label = $d.VolumeName; SizeGB = [math]::Round($d.Size / 1GB, 1) }
    }
}

function Get-CommonFolders {
    # Resolved through Windows so OneDrive-redirected Documents/Desktop are the real ones.
    $dl = $null
    try { $dl = (New-Object -ComObject Shell.Application).NameSpace('shell:Downloads').Self.Path } catch { }
    if (-not $dl) { $dl = Join-Path $env:USERPROFILE 'Downloads' }
    @{
        docs      = [Environment]::GetFolderPath('MyDocuments')
        desktop   = [Environment]::GetFolderPath('Desktop')
        pictures  = [Environment]::GetFolderPath('MyPictures')
        downloads = $dl
        profile   = $env:USERPROFILE
    }
}

function Get-DefaultSkips([string]$Source) {
    # A whole-profile backup starts with the two big media folders (Videos, Music) SKIPPED, because they can fill a USB drive.
    # The window says so in plain words and the person can change it; every other folder starts as backed up.
    if (-not (Test-IsProfileRoot $Source)) { return @() }
    return @('Videos', 'Music' | Where-Object { Test-Path -LiteralPath (Join-Path $Source $_) -PathType Container })
}

function Get-SkipSummary([string]$Source, [string[]]$Skip, $S) {
    # One line for the window: what will NOT be backed up. Empty when nothing is skipped.
    $names = @()
    if (Test-IsProfileRoot $Source) { $names += 'AppData' }
    $names += @($Skip | Where-Object { $_ })
    if ($names.Count -eq 0) { return '' }
    return ($S.skipping -f ($names -join ', '))
}

function Show-SkipDialog {
    # Modal list of the profile's top-level folders; tick the ones NOT to back up. Returns the ticked names, or $null on Cancel.
    param([string]$Lang, [string]$Source, [string[]]$Current, $Owner)
    $S = $Strings.$Lang
    $rtl = ($Lang -eq 'he')
    $names = @()
    foreach ($d in [IO.Directory]::GetDirectories($Source)) {
        $n = [IO.Path]::GetFileName($d)
        if ($n -ieq 'AppData' -or -not (Test-SkipFolderName $n)) { continue }       # AppData is always skipped, so it is not offered
        if (([IO.File]::GetAttributes($d) -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }   # links are never followed anyway
        $names += $n
    }
    $names = @($names | Sort-Object @{ Expression = { $_.StartsWith('.') } }, @{ Expression = { $_ } })   # the person's own folders first, hidden-style ".xyz" folders last
    $dirMark = [string][char]0x200E      # left-to-right mark: keeps a leading "." (".ssh") on the correct side in the Hebrew window; stripped again below
    $FormW = 520; $M = 20
    $form = New-Object System.Windows.Forms.Form
    $form.Text = $S.skipTitle
    $form.ClientSize = New-Object System.Drawing.Size($FormW, 560)
    $form.StartPosition = 'CenterParent'
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.ShowInTaskbar = $false
    $form.Font = New-Object System.Drawing.Font('Segoe UI', 11)
    if ($rtl) { $form.RightToLeft = [System.Windows.Forms.RightToLeft]::Yes }
    $hint = New-Object System.Windows.Forms.Label
    $hint.AutoSize = $false
    $hint.Text = $S.skipHint
    $hint.SetBounds($M, 14, $FormW - 2 * $M, 150)
    $form.Controls.Add($hint)
    $list = New-Object System.Windows.Forms.CheckedListBox
    $list.CheckOnClick = $true
    $list.SetBounds($M, 170, $FormW - 2 * $M, 320)
    foreach ($n in $names) { [void]$list.Items.Add("$dirMark$n$dirMark", (@($Current) -contains $n)) }
    $form.Controls.Add($list)
    $ok = New-Object System.Windows.Forms.Button
    $ok.Text = $S.ok
    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Text = $S.cancel
    $okX = if ($rtl) { $M } else { $FormW - $M - 120 }
    $cancelX = if ($rtl) { $M + 130 } else { $FormW - $M - 250 }
    $ok.SetBounds($okX, 505, 120, 38)
    $cancel.SetBounds($cancelX, 505, 120, 38)
    $form.Controls.Add($ok); $form.Controls.Add($cancel)
    $form.AcceptButton = $ok; $form.CancelButton = $cancel
    $ok.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $cancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    if ($form.ShowDialog($Owner) -ne [System.Windows.Forms.DialogResult]::OK) { return $null }
    # an object, NOT a bare array: "OK with nothing ticked" must not look like Cancel (an empty array on the pipeline is $null)
    return [pscustomobject]@{ Names = @($list.CheckedItems | ForEach-Object { "$_".Trim([char]0x200E) }) }
}

function Get-InstalledConfig {
    $p = Join-Path $InstallDir 'config.json'
    if (Test-Path $p) { try { return (Get-Content $p -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { } }
    return $null
}

# The drives of this backup set as recorded at setup. (An older single-drive install only has a DriveName.)
# Which of them are plugged in right now is Find-BackupDrives (BackupCore.ps1 - the same check the engine uses).
function Get-ConfigDrives($Config) {
    if ($Config.Drives) { return @($Config.Drives) }
    return @([pscustomobject]@{ DriveId = ''; Name = "$($Config.DriveName)"; AddedUtc = '' })
}

function Get-LastStatus {
    $p = Join-Path $UserDataDir 'status.json'
    if (Test-Path $p) { try { return (Get-Content $p -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { } }
    return $null
}

# The language the user last picked sticks: stored per user, used by every window from then on.
function Get-SavedLang {
    $p = Join-Path $UserDataDir 'settings.json'
    if (Test-Path $p) {
        try {
            $l = (Get-Content $p -Raw -Encoding UTF8 | ConvertFrom-Json).Lang
            if ($l -eq 'en' -or $l -eq 'he') { return $l }
        } catch { }
    }
    return $null
}
function Save-Lang([string]$Value) {
    try {
        if (-not (Test-Path $UserDataDir)) { New-Item -ItemType Directory -Path $UserDataDir -Force | Out-Null }
        (@{ Lang = $Value } | ConvertTo-Json) | Set-Content -Path (Join-Path $UserDataDir 'settings.json') -Encoding UTF8
    } catch { }
}

# The desktop icon (created as the signed-in user, so it lands on THEIR desktop).
#
# Creates the "USB Backup" icon on the user's Desktop AND in their Start menu, then CHECKS each one really exists.
# The icon of the other language is removed only after the new one is confirmed, so a failure can never leave the
# user with no icon. Returns what actually exists (and any errors) so the caller never claims an icon that isn't there.
function Install-AppShortcuts([string]$IconLang, [string]$DesktopDir, [string]$StartMenuDir) {
    if (-not $DesktopDir) { $DesktopDir = [Environment]::GetFolderPath('Desktop') }
    if (-not $StartMenuDir) { $StartMenuDir = [Environment]::GetFolderPath('Programs') }
    $res = [ordered]@{ Desktop = $null; StartMenu = $null; Errors = @() }
    $newName = $Strings.$IconLang.shortcutName + '.lnk'
    foreach ($spec in @(@{ Key = 'Desktop'; Dir = $DesktopDir }, @{ Key = 'StartMenu'; Dir = $StartMenuDir })) {
        try {
            if (-not $spec.Dir -or -not (Test-Path -LiteralPath $spec.Dir -PathType Container)) { throw "folder not found: $($spec.Dir)" }
            $path = Join-Path $spec.Dir $newName
            $link = (New-Object -ComObject WScript.Shell).CreateShortcut($path)
            $link.TargetPath = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
            # no -Lang here on purpose: the window uses the user's saved language choice
            $link.Arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$InstalledScript`" -Manage"
            $link.WorkingDirectory = $InstallDir
            $link.IconLocation = "$env:SystemRoot\System32\shell32.dll,7"
            $link.Description = $Strings.$IconLang.title
            $link.Save()
            if (-not (Test-Path -LiteralPath $path)) { throw 'the shortcut file was not created' }
            $res[$spec.Key] = $path
            foreach ($l in 'en', 'he') {                        # only now that the new icon exists: drop the other language's icon
                $old = Join-Path $spec.Dir ($Strings.$l.shortcutName + '.lnk')
                if ($old -ne $path -and (Test-Path -LiteralPath $old)) { Remove-Item -LiteralPath $old -Force }
            }
        } catch {
            $res.Errors += "$($spec.Key): $($_.Exception.Message)"
        }
    }
    if ($res.Errors.Count -gt 0) {
        try {
            if (-not (Test-Path $UserDataDir)) { New-Item -ItemType Directory -Path $UserDataDir -Force | Out-Null }
            Add-Content -Path (Join-Path $UserDataDir 'icon-errors.txt') -Value ("[{0}] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), ($res.Errors -join ' | ')) -Encoding UTF8
        } catch { }
    }
    return [pscustomobject]$res
}

# The icon, the saved language and the log belong to whoever runs this window, and the Scheduled Task is registered for them.
# If it runs as a different account than the person signed in (e.g. "Run as administrator" with another admin's login),
# everything would be set up for the wrong user. Returns the two names when they differ, else $null.
function Get-SignedInUserMismatch([string]$SignedIn, [string]$Running) {
    try {
        if (-not $SignedIn) { $SignedIn = (Get-CimInstance Win32_ComputerSystem).UserName }
        if (-not $Running) { $Running = [Security.Principal.WindowsIdentity]::GetCurrent().Name }
        if ($SignedIn -and $Running -and ($SignedIn -ine $Running)) { return [pscustomobject]@{ Running = $Running; SignedIn = $SignedIn } }
    } catch { }
    return $null
}

# --------------------------------------------------------------------------
#  Setup window
# --------------------------------------------------------------------------
function Show-Wizard {
    param([string]$Lang, [hashtable]$State)

    $S = $Strings.$Lang
    $rtl = ($Lang -eq 'he')
    $FormW = 660; $M = 20   # NB: not $W - PowerShell variables are case-insensitive, it would collide with a $w parameter
    $folders = Get-CommonFolders
    $dy = 24                 # extra height for the longer intro paragraph (kept small: the window must still fit a 768-pixel-high screen)
    $at = Format-DailyTimes (Get-DailyTimes $DailyAt) $Lang    # when the scheduled backups run, shown on the first screen
    $ui = @{ Drives = @() }

    # x position of a control placed $off pixels from the START edge (left for English, right for Hebrew)
    function PX([int]$off, [int]$width) { if ($rtl) { $FormW - $M - $off - $width } else { $M + $off } }

    $form = New-Object System.Windows.Forms.Form
    $form.Text = $S.title
    $form.ClientSize = New-Object System.Drawing.Size($FormW, (650 + $dy))
    $form.StartPosition = 'CenterScreen'
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.Font = New-Object System.Drawing.Font('Segoe UI', 11)
    if ($rtl) { $form.RightToLeft = [System.Windows.Forms.RightToLeft]::Yes }

    function New-Lbl([string]$text, [int]$y, [int]$h, [int]$off = 0, [int]$w = 620, [bool]$bold = $false, [float]$size = 11) {
        $l = New-Object System.Windows.Forms.Label
        $l.AutoSize = $false
        $l.Text = $text
        $style = if ($bold) { [System.Drawing.FontStyle]::Bold } else { [System.Drawing.FontStyle]::Regular }
        $l.Font = New-Object System.Drawing.Font('Segoe UI', $size, $style)
        $l.SetBounds((PX $off $w), $y, $w, $h)
        $form.Controls.Add($l)
        return $l
    }

    # --- header ---
    [void](New-Lbl $S.title 14 36 0 500 $true 16)
    $btnLang = New-Object System.Windows.Forms.Button
    $btnLang.Text = $S.langBtn
    $btnLang.SetBounds((PX 530 90), 14, 90, 34)
    $form.Controls.Add($btnLang)
    # the first screen answers "when will this run?" up front, so the person is never left wondering (schedule = the real one, from -DailyAt)
    [void](New-Lbl ($S.intro -f $at) 58 (50 + $dy) 0 620 $false 10)

    # --- step 1: folder ---
    [void](New-Lbl $S.step1 (118 + $dy) 28 0 620 $true 12)
    [void](New-Lbl $S.step1hint (148 + $dy) 26)
    $ui.FolderButtons = @()
    $i = 0
    foreach ($k in 'docs', 'desktop', 'pictures', 'downloads', 'profile', 'other') {
        $b = New-Object System.Windows.Forms.Button
        $b.Text = $S.$k
        $b.Tag = $k
        $b.FlatStyle = 'Flat'
        $b.SetBounds((PX ($i * 104) 99), (180 + $dy), 99, 48)
        if ($k -ne 'other' -and -not (Test-Path -LiteralPath $folders[$k] -PathType Container)) { $b.Enabled = $false }
        # the whole-user-folder option only where AppData can be recognised and skipped (X:\Users\name); never for a redirected/network profile
        if ($k -eq 'profile' -and -not (Test-IsProfileRoot $folders.profile)) { $b.Enabled = $false }
        $form.Controls.Add($b)
        $ui.FolderButtons += $b
        $i++
    }
    [void](New-Lbl $S.folderLabel (240 + $dy) 24 0 380 $false 10)
    $ui.SkipBtn = New-Object System.Windows.Forms.Button
    $ui.SkipBtn.Text = $S.skipBtn
    $ui.SkipBtn.SetBounds((PX 390 230), (236 + $dy), 230, 30)
    $ui.SkipBtn.Visible = $false
    $form.Controls.Add($ui.SkipBtn)
    $ui.Chosen = New-Lbl '' (268 + $dy) 52 0 620 $true 11
    $ui.Chosen.AutoEllipsis = $true

    # --- step 2: drive ---
    [void](New-Lbl $S.step2 (330 + $dy) 28 0 620 $true 12)
    [void](New-Lbl $S.step2hint (360 + $dy) 50)
    $ui.List = New-Object System.Windows.Forms.CheckedListBox     # tick every drive you want to use
    $ui.List.CheckOnClick = $true
    $ui.List.SetBounds((PX 0 620), (416 + $dy), 620, 100)
    $form.Controls.Add($ui.List)
    $ui.Loading = $false
    $ui.NoDrives = New-Lbl $S.noDrives (416 + $dy) 60
    $ui.NoDrives.ForeColor = [System.Drawing.Color]::Firebrick
    $btnRefresh = New-Object System.Windows.Forms.Button
    $btnRefresh.Text = $S.refresh
    $btnRefresh.SetBounds((PX 0 130), (524 + $dy), 130, 34)
    $form.Controls.Add($btnRefresh)

    # --- install ---
    $ui.Install = New-Object System.Windows.Forms.Button
    $ui.Install.Text = $S.install
    $ui.Install.Font = New-Object System.Drawing.Font('Segoe UI', 13, [System.Drawing.FontStyle]::Bold)
    $ui.Install.FlatStyle = 'Flat'
    $ui.Install.ForeColor = [System.Drawing.Color]::White
    $ui.Install.SetBounds((PX 0 620), (574 + $dy), 620, 52)
    $form.Controls.Add($ui.Install)
    $ui.Note = New-Lbl $S.uacNote (628 + $dy) 20 0 620 $false 9
    $ui.Note.ForeColor = [System.Drawing.Color]::DimGray
    $ui.Note.TextAlign = 'MiddleCenter'

    function Update-Ui {
        foreach ($b in $ui.FolderButtons) {
            $selected = ($State.SourceKey -eq $b.Tag)
            $b.BackColor = if ($selected) { [System.Drawing.Color]::FromArgb(153, 204, 255) } else { [System.Drawing.SystemColors]::Control }
            $b.Font = New-Object System.Drawing.Font('Segoe UI', 11, $(if ($selected) { [System.Drawing.FontStyle]::Bold } else { [System.Drawing.FontStyle]::Regular }))
        }
        $ui.Chosen.Text = if ($State.Source) {
            $sum = Get-SkipSummary $State.Source @($State.Exclude) $S
            if ($sum) { "$($State.Source)`n$sum" } else { $State.Source }
        } else { $S.noFolder }
        $ui.SkipBtn.Visible = [bool]($State.Source -and (Test-IsProfileRoot $State.Source))
        $ui.Install.Enabled = [bool]($State.Source -and @($State.Drives).Count -gt 0)
        $ui.Install.BackColor = if ($ui.Install.Enabled) { [System.Drawing.Color]::FromArgb(46, 125, 50) } else { [System.Drawing.Color]::Gray }
    }

    function Update-Drives {
        $drives = @(Get-UsbDrives)
        $ui.Drives = $drives
        $ui.Loading = $true          # ticking boxes below must not trigger the tick handler
        $ui.List.Items.Clear()
        $ticked = @()
        foreach ($d in $drives) {
            $name = if ($d.Label) { $d.Label } else { $S.noLabel }
            $State.DriveNames[$d.Letter] = $name
            $on = (@($State.Drives) -contains $d.Letter)      # keep earlier ticks; a drive that was unplugged drops out
            if ($on) { $ticked += $d.Letter }
            [void]$ui.List.Items.Add(('{0} {3}({1}){3}  -  {2} GB' -f $name, $d.Letter, $d.SizeGB, $LRM), $on)
        }
        if ($ticked.Count -eq 0 -and $drives.Count -eq 1) {   # exactly one drive plugged in and nothing ticked yet: tick it for them
            $ui.List.SetItemChecked(0, $true)
            $ticked = @($drives[0].Letter)
        }
        $State.Drives = @($ticked)
        $ui.Loading = $false
        $ui.List.Visible = ($drives.Count -gt 0)
        $ui.NoDrives.Visible = ($drives.Count -eq 0)
        Update-Ui
    }

    # --- events ---
    $btnLang.Add_Click({ $State.Toggle = $true; $form.Close() })

    foreach ($b in $ui.FolderButtons) {
        $b.Add_Click({
            param($sender, $e)
            $key = $sender.Tag
            if ($key -eq 'other') {
                $fb = New-Object System.Windows.Forms.FolderBrowserDialog
                $fb.Description = $S.browseDesc
                $fb.ShowNewFolderButton = $false
                $fb.SelectedPath = $env:USERPROFILE   # opens at the user's home: Desktop, Documents, Downloads...
                if ($fb.ShowDialog($form) -ne [System.Windows.Forms.DialogResult]::OK) { return }
                $State.Source = $fb.SelectedPath.TrimEnd('\')
            } else {
                $State.Source = $folders[$key]
            }
            $State.SourceKey = $key
            $State.Exclude = @(Get-DefaultSkips $State.Source)   # a new folder choice starts from its defaults
            Update-Ui
        })
    }
    $ui.SkipBtn.Add_Click({
        $picked = Show-SkipDialog -Lang $Lang -Source $State.Source -Current @($State.Exclude) -Owner $form
        if ($null -ne $picked) { $State.Exclude = @($picked.Names) }    # $null = Cancel; OK with nothing ticked is an object with an empty list
        Update-Ui
    })

    $ui.List.Add_ItemCheck({
        param($sender, $e)
        if ($ui.Loading) { return }
        $letter = $ui.Drives[$e.Index].Letter
        $cur = @(@($State.Drives) | Where-Object { $_ -ne $letter })
        if ($e.NewValue -eq [System.Windows.Forms.CheckState]::Checked) { $cur += $letter }
        $State.Drives = @($cur)
        Update-Ui
    })
    $btnRefresh.Add_Click({ Update-Drives })

    $msgOpts = if ($rtl) { [System.Windows.Forms.MessageBoxOptions]'RtlReading,RightAlign' } else { [System.Windows.Forms.MessageBoxOptions]0 }
    $ui.Install.Add_Click({
        foreach ($dl in @($State.Drives)) {
            if ($State.Source -like "$dl\*") {
                [void][System.Windows.Forms.MessageBox]::Show($form, $S.errOnDrive, $S.title, 'OK', 'Warning', 'Button1', $msgOpts)
                return
            }
        }
        $ui.Install.Enabled = $false
        $ui.Install.Text = $S.installing
        $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
        [System.Windows.Forms.Application]::DoEvents()
        try {
            $r = Invoke-ElevatedSetup -Source $State.Source -Letters (@($State.Drives) -join ',') -PumpUi -Exclude (@($State.Exclude) -join '|')
        } finally {
            $form.Cursor = [System.Windows.Forms.Cursors]::Default
        }
        if ($r.ok) {
            $icons = $null
            try { $icons = Install-AppShortcuts $Lang } catch { }
            # first backup now, in the background, as this user
            Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden -ArgumentList @(
                '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', "`"$InstalledEngine`"", '-SettleSeconds', '0')
            $at = Format-DailyTimes (Get-DailyTimes $DailyAt) $Lang
            $driveText = (@($State.Drives | ForEach-Object { "$($State.DriveNames[$_]) $LRM($_)$LRM" }) -join ', ')
            $sumLine = Get-SkipSummary $State.Source @($State.Exclude) $S
            $text = ($S.doneBody -f $(if ($sumLine) { "$($State.Source)`n$sumLine" } else { $State.Source }), $driveText) + "`n`n" +
                ($S.dailyNote -f $at) + "`n`n" +
                $(if (@($State.Drives).Count -eq 1) { $S.addDriveNote + "`n`n" } else { '' }) +
                $(if ($icons -and $icons.Desktop) { $S.iconNote -f $S.shortcutName }          # say only what is really there
                  elseif ($icons -and $icons.StartMenu) { $S.iconNoteStart -f $S.shortcutName }
                  else { $S.iconNoteNone }) + "`n`n" + $S.firstBackup
            [void][System.Windows.Forms.MessageBox]::Show($form, $text, $S.doneTitle, 'OK', 'Information', 'Button1', $msgOpts)
            $State.Done = $true
            $form.Close()
        } else {
            $text = if ($r.denied) { $S.denied } else { $S.failBody -f $r.error }
            [void][System.Windows.Forms.MessageBox]::Show($form, $text, $S.failTitle, 'OK', 'Warning', 'Button1', $msgOpts)
            $ui.Install.Text = $S.install
            Update-Ui
        }
    })

    $form.Add_Shown({ $form.Activate() })
    Update-Drives

    if ($PreviewPath) { Save-Preview $form "$PreviewPath" ; return }
    [void]$form.ShowDialog()
}

# Testing aid: real screen capture (DrawToBitmap mis-draws right-to-left windows).
function Save-Preview($form, [string]$Path) {
    $form.TopMost = $true
    $form.Show()
    for ($n = 0; $n -lt 8; $n++) { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 100 }
    $bmp = New-Object System.Drawing.Bitmap($form.Width, $form.Height)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.CopyFromScreen($form.Location, [System.Drawing.Point]::Empty, $form.Size)
    $g.Dispose()
    $bmp.Save($Path, [System.Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()
    $form.Close()
}

# --------------------------------------------------------------------------
#  Desktop-icon window: Back up now / Change folder or drive
# --------------------------------------------------------------------------
function Show-Manager {
    param([string]$Lang, $Config, [hashtable]$State)

    $S = $Strings.$Lang
    $rtl = ($Lang -eq 'he')
    $FormW = 660; $M = 20
    # shows what was actually installed (old installs stored a single time, e.g. "12:30")
    $at = Format-DailyTimes (Get-DailyTimes $(if ($Config.DailyAt) { "$($Config.DailyAt)" } else { $DailyAt })) $Lang
    $ui = @{}

    function PX([int]$off, [int]$width) { if ($rtl) { $FormW - $M - $off - $width } else { $M + $off } }

    $form = New-Object System.Windows.Forms.Form
    $form.Text = $S.title
    $form.ClientSize = New-Object System.Drawing.Size($FormW, 590)
    $form.StartPosition = 'CenterScreen'
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.Font = New-Object System.Drawing.Font('Segoe UI', 11)
    if ($rtl) { $form.RightToLeft = [System.Windows.Forms.RightToLeft]::Yes }

    function New-Lbl([string]$text, [int]$y, [int]$h, [int]$off = 0, [int]$w = 620, [bool]$bold = $false, [float]$size = 11) {
        $l = New-Object System.Windows.Forms.Label
        $l.AutoSize = $false
        $l.Text = $text
        $style = if ($bold) { [System.Drawing.FontStyle]::Bold } else { [System.Drawing.FontStyle]::Regular }
        $l.Font = New-Object System.Drawing.Font('Segoe UI', $size, $style)
        $l.SetBounds((PX $off $w), $y, $w, $h)
        $form.Controls.Add($l)
        return $l
    }
    function New-Btn([string]$text, [int]$y, [int]$h) {
        $b = New-Object System.Windows.Forms.Button
        $b.Text = $text
        $b.SetBounds((PX 0 620), $y, 620, $h)
        $form.Controls.Add($b)
        return $b
    }

    [void](New-Lbl $S.title 14 36 0 500 $true 16)
    $btnLang = New-Object System.Windows.Forms.Button
    $btnLang.Text = $S.langBtn
    $btnLang.SetBounds((PX 530 90), 14, 90, 34)
    $form.Controls.Add($btnLang)

    $gray = [System.Drawing.Color]::DimGray
    $l1 = New-Lbl $S.manageFolder 70 22 0 620 $false 10; $l1.ForeColor = $gray
    $ui.Folder = New-Lbl '' 94 48 0 620 $true 11
    $ui.Folder.AutoEllipsis = $true
    # every drive of the backup set, one line each: name, plugged in or not, and its OWN last backup
    $l2 = New-Lbl $S.manageDrive 150 22 0 620 $false 10; $l2.ForeColor = $gray
    $ui.DriveList = New-Object System.Windows.Forms.ListBox
    $ui.DriveList.SetBounds((PX 0 620), 174, 620, 132)
    $ui.DriveList.Font = New-Object System.Drawing.Font('Segoe UI', 10)
    $ui.DriveList.SelectionMode = 'None'
    $ui.DriveList.HorizontalScrollbar = $true
    $ui.DriveList.IntegralHeight = $false
    $form.Controls.Add($ui.DriveList)

    $ui.Now = New-Btn $S.backupNow 322 58
    $ui.Now.Font = New-Object System.Drawing.Font('Segoe UI', 14, [System.Drawing.FontStyle]::Bold)
    $ui.Now.FlatStyle = 'Flat'
    $ui.Now.BackColor = [System.Drawing.Color]::FromArgb(46, 125, 50)
    $ui.Now.ForeColor = [System.Drawing.Color]::White
    $ui.Change = New-Btn $S.change 394 48
    $info = New-Lbl ($S.autoInfo -f $at) 458 52 0 620 $false 10
    $info.ForeColor = $gray
    $ui.Close = New-Btn $S.close 540 34

    function Update-Status {
        $sum = Get-SkipSummary "$($Config.SourcePath)" @($Config.ExcludeFolders) $S
        $ui.Folder.Text = if ($sum) { "$($Config.SourcePath)`n$sum" } else { "$($Config.SourcePath)" }
        $members = @(Find-BackupDrives -BackupId "$($Config.BackupId)")        # drives of this set that are plugged in now
        $st = Get-LastStatus
        $entries = @(); if ($st -and $st.Drives) { $entries = @($st.Drives) }
        $legacy = ($entries.Count -eq 0 -and $st)                                # status written by an older version: one overall result
        $matched = @{}

        $mk = {
            param([string]$name, $conn, [string]$driveId)
            $nm = if ($name) { $name } else { $S.noLabel }
            $head = if ($conn) { "$nm $LRM($($conn.Letter))$LRM - $($S.driveConnected)" } else { "$nm - $($S.driveMissing)" }
            $e = $null
            if ($driveId) { $e = $entries | Where-Object { $_.DriveId -eq $driveId } | Select-Object -First 1 }
            if (-not $e -and $conn) { $e = $entries | Where-Object { -not $_.DriveId -and $_.Drive -eq $conn.Letter } | Select-Object -First 1 }
            if (-not $e -and $legacy) { $e = $st }
            $tail = if (-not $e) { "$($S.lastBackup) $($S.never)" } elseif ($e.Ok) { "$($S.lastBackup) $($e.Time)" } else { "$($S.lastFailed) $($e.Message)" }
            return "$head  |  $tail"
        }

        $lines = @()
        foreach ($d in @(Get-ConfigDrives $Config)) {
            $conn = $null
            if ($d.DriveId) { $conn = $members | Where-Object { $_.DriveId -eq $d.DriveId } | Select-Object -First 1 }
            else { $conn = $members | Where-Object { -not $matched[$_.Letter] } | Select-Object -First 1 }   # older install: no DriveId on record
            if ($conn) { $matched[$conn.Letter] = $true }
            $lines += (& $mk "$($d.Name)" $conn "$($d.DriveId)")
        }
        foreach ($m in $members) {                                              # in the set (e.g. added from another PC) but not in this PC's list
            if (-not $matched[$m.Letter]) { $lines += (& $mk '' $m "$($m.DriveId)") }
        }
        $ui.DriveList.Items.Clear()
        foreach ($ln in $lines) { [void]$ui.DriveList.Items.Add($ln) }
    }

    $msgOpts = if ($rtl) { [System.Windows.Forms.MessageBoxOptions]'RtlReading,RightAlign' } else { [System.Windows.Forms.MessageBoxOptions]0 }

    $btnLang.Add_Click({ $State.Action = 'toggle'; $form.Close() })
    $ui.Close.Add_Click({ $State.Action = 'close'; $form.Close() })
    $ui.Change.Add_Click({ $State.Action = 'change'; $form.Close() })

    $ui.Now.Add_Click({
        if (@(Find-BackupDrives -BackupId "$($Config.BackupId)").Count -eq 0) {
            [void][System.Windows.Forms.MessageBox]::Show($form, $S.plugIn, $S.title, 'OK', 'Information', 'Button1', $msgOpts)
            return
        }
        $ui.Now.Enabled = $false
        $ui.Change.Enabled = $false
        $ui.Now.Text = $S.running
        $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
        [System.Windows.Forms.Application]::DoEvents()
        try {
            $p = Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden -PassThru -ArgumentList @(
                '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', "`"$InstalledEngine`"", '-SettleSeconds', '0', '-NoToast')
            while (-not $p.HasExited) { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 100 }
        } finally {
            $form.Cursor = [System.Windows.Forms.Cursors]::Default
        }
        $ui.Now.Text = $S.backupNow
        $ui.Now.Enabled = $true
        $ui.Change.Enabled = $true
        Update-Status
        $st = Get-LastStatus
        if ($p.ExitCode -eq 2) {
            [void][System.Windows.Forms.MessageBox]::Show($form, $S.alreadyRunning, $S.title, 'OK', 'Information', 'Button1', $msgOpts)
        } elseif ($p.ExitCode -eq 0 -and $st -and $st.Ok) {
            [void][System.Windows.Forms.MessageBox]::Show($form, $S.okDone, $S.title, 'OK', 'Information', 'Button1', $msgOpts)
        } else {
            $why = if ($st -and $st.Message) { $st.Message } else { "exit code $($p.ExitCode)" }
            [void][System.Windows.Forms.MessageBox]::Show($form, ($S.failRun -f $why), $S.title, 'OK', 'Warning', 'Button1', $msgOpts)
        }
    })

    $form.Add_Shown({ $form.Activate() })
    Update-Status
    if ($PreviewPath) { Save-Preview $form "$PreviewPath" ; return }
    [void]$form.ShowDialog()
}

# --------------------------------------------------------------------------
#  Main
# --------------------------------------------------------------------------
function Invoke-WizardLoop([hashtable]$State) {
    do {
        $State.Toggle = $false
        Show-Wizard -Lang $script:Lang -State $State
        if ($State.Toggle) {
            $script:Lang = if ($script:Lang -eq 'he') { 'en' } else { 'he' }
            Save-Lang $script:Lang
        }
    } while ($State.Toggle)
}

try {
    # Language: the user's last pick always wins; Windows' language is only the first-run default.
    # (A technician's explicit -Lang wins for the setup window; the desktop icon never forces one.)
    $explicitLang = $PSBoundParameters.ContainsKey('Lang')
    $savedLang = Get-SavedLang
    $windowsLang = 'en'
    try {
        if ((Get-UICulture).Name -like 'he*' -or (Get-WinSystemLocale).Name -like 'he*') { $windowsLang = 'he' }
    } catch { }
    if ($Manage) {
        $Lang = if ($savedLang) { $savedLang } elseif ($explicitLang) { $Lang } else { $windowsLang }
    } else {
        $Lang = if ($explicitLang) { $Lang } elseif ($savedLang) { $savedLang } else { $windowsLang }
    }
    # Setup only: refuse (unless told to continue) when this window runs as a different account than the person signed in -
    # the icon, language and Scheduled Task would all be created for the wrong user.
    if (-not $Manage -and -not $PreviewPath) {
        $mm = Get-SignedInUserMismatch
        if ($mm) {
            $wo = if ($Lang -eq 'he') { [System.Windows.Forms.MessageBoxOptions]'RtlReading,RightAlign' } else { [System.Windows.Forms.MessageBoxOptions]0 }
            $answer = [System.Windows.Forms.MessageBox]::Show(($Strings.$Lang.wrongAccount -f $mm.Running, $mm.SignedIn), $Strings.$Lang.title, 'YesNo', 'Warning', 'Button2', $wo)
            if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { exit 0 }
        }
    }
    $wizardState = @{ Source = $null; SourceKey = $null; Exclude = @(); Drives = @(); DriveNames = @{}; Toggle = $false; Done = $false }
    if ($PreviewPath -and -not $Manage) {
        $wizardState.Source = (Get-CommonFolders).docs
        $wizardState.SourceKey = 'docs'
        if ($ExcludeFolders -eq 'preview-profile') {     # testing aid: render the whole-user-folder choice
            $wizardState.Source = (Get-CommonFolders).profile
            $wizardState.SourceKey = 'profile'
            $wizardState.Exclude = @(Get-DefaultSkips $wizardState.Source)
        }
    }

    if (-not $Manage) {
        Invoke-WizardLoop $wizardState
    } else {
        while ($true) {
            $cfg = Get-InstalledConfig
            if (-not $cfg) {
                [void][System.Windows.Forms.MessageBox]::Show($Strings.$Lang.notInstalled, $Strings.$Lang.title, 'OK', 'Information')
                Invoke-WizardLoop $wizardState
                break
            }
            $mgr = @{ Action = 'close' }
            Show-Manager -Lang $Lang -Config $cfg -State $mgr
            if ($PreviewPath) { break }
            if ($mgr.Action -eq 'toggle') {
                $Lang = if ($Lang -eq 'he') { 'en' } else { 'he' }
                Save-Lang $Lang
                try { [void](Install-AppShortcuts $Lang) } catch { }   # renames the icon to match ("USB Backup" / Hebrew name)
                continue
            }
            if ($mgr.Action -eq 'change') {
                # open the setup window pre-filled with the current choices
                $common = Get-CommonFolders
                $wizardState.Source = "$($cfg.SourcePath)"
                $wizardState.Exclude = @(@($cfg.ExcludeFolders) | Where-Object { $_ })     # keep what was chosen last time
                $wizardState.SourceKey = 'other'
                foreach ($k in $common.Keys) { if ($common[$k] -eq $wizardState.Source) { $wizardState.SourceKey = $k } }
                $wizardState.Drives = @(@(Find-BackupDrives -BackupId "$($cfg.BackupId)") | ForEach-Object { $_.Letter })   # the set's drives that are plugged in
                Invoke-WizardLoop $wizardState
                continue
            }
            break
        }
    }
}
catch {
    [void][System.Windows.Forms.MessageBox]::Show("$($_.Exception.Message)`n`n(line $($_.InvocationInfo.ScriptLineNumber))", 'USB Backup', 'OK', 'Error')
    exit 1
}
