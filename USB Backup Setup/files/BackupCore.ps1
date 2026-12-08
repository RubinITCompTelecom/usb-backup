<#
.SYNOPSIS
    The safety-critical core of the USB backup. Dot-sourced by Backup-ToUsb.ps1
    (and by the safety tests).

.DESCRIPTION
    THE RULE THIS FILE EXISTS TO ENFORCE:
        The backup may READ the folder on the PC. It may WRITE only inside
        "<backup drive>\RIT-Backup\" (the backup area) and inside its own
        %LOCALAPPDATA%\RIT-UsbBackup folder (log + status). It never deletes,
        moves, renames or edits anything, anywhere.

    How that is made structural rather than just intended:
      1. Every write goes through ONE of the guarded functions below
         (New-SafeDirectory, Copy-SafeFile, Write-SafeText, Add-SafeText,
         Invoke-SafeRobocopy). Each calls Assert-SafeWritePath first, which
         throws unless the target is inside an allowed write root.
      2. There is no delete / move / rename code at all. Replacing a file is
         done by overwriting it in the backup area.
      3. robocopy is only ever called from Invoke-SafeRobocopy, with a fixed
         set of switches. It copies SOURCE -> DEST only; the switches that can
         change or remove files in the source (/MOV /MOVE /MIR /PURGE /M /A+ /A-
         and similar) are never present. The source is the first argument and
         is never the destination.
      4. Tests\Test-BackupSafety.ps1 scans this file and Backup-ToUsb.ps1 for
         forbidden commands/switches, and proves with real files that the
         source folder is byte-for-byte unchanged after backups. Run it after
         every change to this file.

    PREVIOUS VERSIONS: before a changed file overwrites its backup copy, the
    existing backup copy is first COPIED (not moved) to
    "RIT-Backup\<PC>\_Previous Versions\<folder>\<same relative path>",
    replacing the older previous copy. So each changed file has exactly two
    copies on the drive: current and the one before it.

    Keep this file pure ASCII (Windows PowerShell 5.1 on a Hebrew PC reads a
    BOM-less script as Windows-1255).
#>

$script:SafeWriteRoots = @()
$script:UserRoot = $null
$script:PreviousFolderName = '_Previous Versions'

# ---------------------------------------------------------------------------
#  Path helpers (pure string logic - they never touch the disk)
# ---------------------------------------------------------------------------
function ConvertTo-LongPath {
    # \\?\ prefix so .NET can handle paths over 260 characters. Only applied AFTER the guard has checked the plain path.
    param([string]$Path)
    if ($Path.StartsWith('\\?\')) { return $Path }
    if ($Path.StartsWith('\\')) { return '\\?\UNC\' + $Path.Substring(2) }
    return '\\?\' + $Path
}

function Test-PathUnder {
    # True when $Path is $Root itself or inside it. The trailing backslash stops "E:\RIT-BackupX" counting as inside "E:\RIT-Backup".
    param([string]$Path, [string]$Root)
    $p = ($Path -replace '/', '\').TrimEnd('\') + '\'
    $r = ($Root -replace '/', '\').TrimEnd('\') + '\'
    return $p.StartsWith($r, [StringComparison]::OrdinalIgnoreCase)
}

function Test-IsProfileRoot {
    # True for a user's profile folder itself: "<drive>:\Users\<name>". Pure string logic.
    param([string]$Path)
    return ((($Path -replace '/', '\').TrimEnd('\')) -match '^[A-Za-z]:\\Users\\[^\\]+$')
}

function Get-ProfileSkips {
    # What a whole-profile backup never copies, because it is useless in a backup and (for NTUSER) always locked:
    #   AppData      - programs' caches and settings (huge, constantly changing, not the person's files)
    #   NTUSER.DAT*  - the loaded registry hive: Windows keeps it open, so it can never be copied and would fail every run
    # (Junctions like "Application Data" are already skipped by /XJ.) Returns the lists Invoke-SafeRobocopy takes.
    param([string]$Source)
    return [pscustomobject]@{
        Dirs  = @(($Source -replace '/', '\').TrimEnd('\') + '\AppData')
        Files = @('NTUSER.DAT*')
    }
}

function Test-SkipFolderName {
    # A "folder to skip" is one top-level folder NAME inside the chosen folder - never a path, never a wildcard.
    param([string]$Name)
    return ($Name -match '^[^\\/:*?"<>|\x00-\x1f]+$' -and $Name -ne '.' -and $Name -ne '..' -and -not $Name.EndsWith('.') -and $Name -eq $Name.Trim())
}

function Test-IsReparsePoint {
    # True if the folder exists and is a junction / symlink. We refuse to write through one.
    param([string]$Path)
    $lp = ConvertTo-LongPath $Path
    if (-not [IO.Directory]::Exists($lp)) { return $false }
    return (([IO.File]::GetAttributes($lp) -band [IO.FileAttributes]::ReparsePoint) -ne 0)
}

# ---------------------------------------------------------------------------
#  THE GUARD
# ---------------------------------------------------------------------------
function Assert-SafeWritePath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { throw 'SAFETY: empty write path.' }
    $p = $Path -replace '/', '\'
    if ($p.StartsWith('\\?\')) { throw "SAFETY: the guard takes plain paths: $Path" }
    if ($p -notmatch '^([A-Za-z]:\\|\\\\[^\\]+\\[^\\]+\\)') { throw "SAFETY: a write path must be a local drive path or a network share path: $Path" }
    if ($p.Substring(2).Contains(':')) { throw "SAFETY: stream/odd path refused: $Path" }
    foreach ($seg in ($p -split '\\')) {
        if ($seg -eq '..' -or $seg -eq '.') { throw "SAFETY: path contains a relative segment: $Path" }
    }
    foreach ($root in $script:SafeWriteRoots) {
        if (Test-PathUnder $p $root) { return }
    }
    throw "SAFETY: refusing to write outside the backup area: $Path"
}

function Initialize-BackupCore {
    # Registers the per-user folder (log + status) as the ONLY write root outside the backup drive.
    param([Parameter(Mandatory)][string]$UserDataDir)
    $script:UserRoot = ($UserDataDir -replace '/', '\').TrimEnd('\')
    $script:SafeWriteRoots = @("$($script:UserRoot)\")
    New-SafeDirectory $script:UserRoot
}

# ---------------------------------------------------------------------------
#  Guarded write operations - the ONLY places files are created or changed
# ---------------------------------------------------------------------------
function New-SafeDirectory {
    param([string]$Path)
    Assert-SafeWritePath $Path
    [void][IO.Directory]::CreateDirectory((ConvertTo-LongPath $Path))
}

function Copy-SafeFile {
    # Copies a file that is ALREADY inside the backup area to another place inside it. Never reads from / writes to the PC's own files.
    param([string]$From, [string]$To)
    Assert-SafeWritePath $To
    Assert-SafeWritePath $From
    $t = ConvertTo-LongPath $To
    if ([IO.File]::Exists($t)) {
        # an old previous copy that was read-only must not block replacing it (this is a file in the backup area)
        [IO.File]::SetAttributes($t, [IO.FileAttributes]::Normal)
    }
    [IO.File]::Copy((ConvertTo-LongPath $From), $t, $true)
}

function Write-SafeText {
    param([string]$Path, [string]$Text)
    Assert-SafeWritePath $Path
    [IO.File]::WriteAllText((ConvertTo-LongPath $Path), $Text, (New-Object System.Text.UTF8Encoding($false)))
}

function Add-SafeText {
    param([string]$Path, [string]$Text)
    Assert-SafeWritePath $Path
    [IO.File]::AppendAllText((ConvertTo-LongPath $Path), $Text, (New-Object System.Text.UTF8Encoding($false)))
}

function Invoke-SafeRobocopy {
    # The ONLY place robocopy is run. Copies $Source -> $Dest. Returns robocopy's exit code.
    # The switch list is fixed here on purpose: no /MOV /MOVE /MIR /PURGE /M /A+ /A- /SEC... can reach the source.
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Dest,
        [Parameter(Mandatory)][string]$LogFile,
        [string[]]$ExcludeDirs = @(),    # full paths of folders INSIDE $Source that are skipped (never read, never copied)
        [string[]]$ExcludeFiles = @(),   # file name patterns that are skipped (names only, no path)
        [string[]]$IncludeFiles = @(),   # when given, ONLY files matching these name patterns are copied (names only, no path)
        [switch]$SkipCloudOnly,          # skip online-only placeholder files (the Offline attribute): they are never downloaded
        [scriptblock]$OnFileProgress,
        [int]$RetryCount = 2,
        [int]$RetryWaitSeconds = 5,
        [switch]$ListOnly
    )
    Assert-SafeWritePath $Dest
    Assert-SafeWritePath $LogFile
    if (Test-PathUnder $Dest $Source) { throw 'SAFETY: the backup destination is inside the source folder.' }
    if (Test-PathUnder $Source $Dest) { throw 'SAFETY: the source folder is inside the backup destination.' }
    # Exclusions can only REMOVE things from the copy. They are still validated: a bad entry must fail closed, not be guessed at.
    $srcNorm = ($Source -replace '/', '\').TrimEnd('\')
    foreach ($d in @($ExcludeDirs)) {
        $dn = ($d -replace '/', '\')
        if ([string]::IsNullOrWhiteSpace($dn) -or $dn.EndsWith('\') -or $dn -match '[*?"<>|]' -or $dn.Substring(2).Contains(':') -or
            (($dn -split '\\') -contains '..') -or (($dn -split '\\') -contains '.') -or
            -not (Test-PathUnder $dn $srcNorm) -or ($dn -ieq $srcNorm)) {
            throw "SAFETY: unusable folder to skip: $d"
        }
    }
    foreach ($f in @($ExcludeFiles)) {
        if ([string]::IsNullOrWhiteSpace($f) -or $f -match '[\\/:"<>|]') { throw "SAFETY: unusable file pattern to skip: $f" }
    }
    foreach ($f in @($IncludeFiles)) {
        if ([string]::IsNullOrWhiteSpace($f) -or $f -match '[\\/:"<>|]' -or $f.StartsWith('/') -or $f.StartsWith('-')) { throw "SAFETY: unusable file pattern to copy: $f" }
    }
    if ($RetryCount -lt 0 -or $RetryCount -gt 10) { throw "SAFETY: unusable number of retries: $RetryCount" }
    if ($RetryWaitSeconds -lt 0 -or $RetryWaitSeconds -gt 30) { throw "SAFETY: unusable wait between retries: $RetryWaitSeconds" }

    # Decision switches - IDENTICAL for the dry-run list and the real copy, so the list is exactly what the copy will do:
    #   /E   all subfolders
    #   /XJ  do not follow junctions/symlinks (no loops, never wander outside the chosen folder)
    #   /FFT tolerate the 2-second timestamp granularity of FAT/exFAT USB drives
    # Deliberately NO /XO: the PC is the source of truth. With /XO a half-copied file (its timestamp is "now", i.e. newer
    # than the source) would be skipped forever, and restoring an older version of a document would never be backed up.
    # A file is copied when it is missing, or its size or timestamp differs.
    #   /XD / /XF  skip the folders / file patterns passed in (only ever added when the list is not empty: a bare /XD would
    #              swallow the next switch)
    $decide = @($(if (@($IncludeFiles).Count -gt 0) { '/S' } else { '/E' }), '/XJ', '/FFT')
    if ($SkipCloudOnly) { $decide += '/XA:O' }
    if (@($ExcludeDirs).Count -gt 0) { $decide += '/XD'; $decide += @($ExcludeDirs) }
    if (@($ExcludeFiles).Count -gt 0) { $decide += '/XF'; $decide += @($ExcludeFiles) }
    if ($ListOnly) {
        $mode = @('/L', '/FP', '/NS', '/NC', '/NDL', '/NJH', '/NJS', '/NP', '/R:0', '/W:0')
    } else {
        $mode = @("/R:$RetryCount", "/W:$RetryWaitSeconds", '/NP', '/NFL', '/NDL')
    }
    if ($OnFileProgress -and -not $ListOnly) {
        $mode = @("/R:$RetryCount", "/W:$RetryWaitSeconds", '/TEE', '/NDL', '/BYTES')
        $fileName = ''
        & robocopy.exe $Source $Dest @IncludeFiles @decide @mode "/UNILOG:$LogFile" | ForEach-Object {
            # Showing progress must never stop the copy. The console shows some file names with characters that are not
            # allowed in a path (curly quotes arrive as straight ones), and the caller's script block can fail too.
            try {
                $line = $_ -replace '\x00', ''
                if ($line -match '^\s*(\d+(?:[.,]\d+)?)%\s*$' -and $fileName) {
                    $pct = [int][Math]::Floor([double]($Matches[1] -replace ',', '.'))
                    & $OnFileProgress $fileName $pct
                } elseif ($line -match '\t\s*\d+\t(.+)$') {
                    $fileName = [string]$Matches[1]
                    $cut = $fileName.LastIndexOf('\')
                    if ($cut -ge 0) { $fileName = $fileName.Substring($cut + 1) }
                }
            } catch { }
        }
    } else {
        & robocopy.exe $Source $Dest @IncludeFiles @decide @mode "/UNILOG:$LogFile" | Out-Null
    }
    return [int]$LASTEXITCODE
}

# ---------------------------------------------------------------------------
#  "Backup finished / failed" notifications: WHEN to tell the person (pure logic) and what to say.
#  The popup itself is Show-Toast.ps1. Nothing here touches the PC's files; the only write is notify.json in the per-user folder.
#
#  Rules (kept small on purpose, so it never becomes nagging):
#    - a drive that FAILED: tell once, then again only after 24 hours (the backup runs 3 times a day, a stuck file would nag)
#    - a drive that WORKS AGAIN after a failure: tell once
#    - a drive that copied something new (robocopy exit bit 1): "finished". A run with nothing new is silent.
#  Memory is per drive (notify.json), so one drive's problem is never mistaken for another drive's recovery.
# ---------------------------------------------------------------------------
function Read-NotifyState {
    try {
        $lp = ConvertTo-LongPath "$($script:UserRoot)\notify.json"
        if ([IO.File]::Exists($lp)) { return ([IO.File]::ReadAllText($lp) | ConvertFrom-Json) }
    } catch { }
    return $null      # missing or unreadable: start fresh (the worst case is one extra popup)
}

function Save-NotifyState {
    param($State)
    try { Write-SafeText "$($script:UserRoot)\notify.json" ($State | ConvertTo-Json -Depth 6) } catch { }
}

function Get-ToastPlan {
    # $Results: one object per drive just backed up (Drive, DriveId, Ok, RobocopyCode). An engine-level failure is passed
    # as DriveId 'engine' with Ok = $false. Returns Kind (failed | recovered | finished | none), the drive letters it is
    # about, and the State to save (the caller saves it even when the popup is suppressed).
    param($Results, $Previous, [datetime]$NowUtc = [datetime]::UtcNow, [int]$RepeatHours = 24)
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $state = [ordered]@{}
    if ($Previous -and $Previous.Drives) { foreach ($p in $Previous.Drives.PSObject.Properties) { $state[$p.Name] = $p.Value } }
    $fail = @(); $back = @(); $fin = @(); $sawEngine = $false
    foreach ($r in @($Results)) {
        $key = if ($r.DriveId) { "id:$($r.DriveId)" } else { "letter:$($r.Drive)" }
        if ($r.DriveId -eq 'engine') { $sawEngine = $true }
        $old = $state[$key]
        $oldFailed = [bool]($old -and $old.Status -eq 'failed')
        if (-not $r.Ok) {
            $last = $null
            if ($oldFailed -and $old.LastFailNotifyUtc) {
                try { $last = ([datetime]::Parse([string]$old.LastFailNotifyUtc, $inv, [Globalization.DateTimeStyles]::RoundtripKind)).ToUniversalTime() } catch { }
            }
            $due = (-not $oldFailed) -or ($null -eq $last) -or (($NowUtc - $last).TotalHours -ge $RepeatHours)
            if ($due) { $fail += [string]$r.Drive; $stamp = $NowUtc.ToUniversalTime().ToString('o') } else { $stamp = [string]$old.LastFailNotifyUtc }
            $state[$key] = [ordered]@{ Status = 'failed'; LastFailNotifyUtc = $stamp }
        } else {
            if ($oldFailed) { $back += [string]$r.Drive }
            elseif ($null -ne $r.RobocopyCode -and (([int]$r.RobocopyCode -band 1) -ne 0)) { $fin += [string]$r.Drive }
            $state[$key] = [ordered]@{ Status = 'ok'; LastFailNotifyUtc = $null }
        }
    }
    # a normal run after an engine-level failure means that problem is gone
    if (-not $sawEngine -and $state['id:engine'] -and $state['id:engine'].Status -eq 'failed' -and @($Results).Count -gt 0) {
        $back += ''
        $state['id:engine'] = [ordered]@{ Status = 'ok'; LastFailNotifyUtc = $null }
    }
    $kind = 'none'; $drives = @()
    if ($fail.Count -gt 0) { $kind = 'failed'; $drives = $fail }
    elseif ($back.Count -gt 0) { $kind = 'recovered'; $drives = $back }
    elseif ($fin.Count -gt 0) { $kind = 'finished'; $drives = $fin }
    return [pscustomobject]@{ Kind = $kind; Drives = @($drives | Where-Object { $_ } | Select-Object -Unique); State = [ordered]@{ Drives = $state } }
}

function Get-ToastText {
    # $S = the strings of ONE language. $Lrm keeps "E:" from scrambling inside Hebrew text.
    param($Plan, $S, [string]$Lrm = '')
    $names = @($Plan.Drives | ForEach-Object { "$Lrm$_$Lrm" })
    $where = if ($names.Count -gt 0) { $names -join ', ' } else { [string]$S.toastThisPc }
    switch ($Plan.Kind) {
        'failed'    { return [pscustomobject]@{ Title = [string]$S.toastFailTitle; Body = ([string]$S.toastFailBody -f $where, $S.shortcutName) } }
        'recovered' { return [pscustomobject]@{ Title = [string]$S.toastBackTitle; Body = ([string]$S.toastBackBody -f $where) } }
        'finished'  { return [pscustomobject]@{ Title = [string]$S.toastOkTitle;   Body = ([string]$S.toastOkBody -f $where) } }
    }
    return $null
}

# ---------------------------------------------------------------------------
#  Log + status (per-user folder only)
# ---------------------------------------------------------------------------
function Write-BackupLog {
    param([string]$Message)
    try {
        $log = "$($script:UserRoot)\backup.log"
        $lp = ConvertTo-LongPath $log
        if ([IO.File]::Exists($lp) -and ([IO.FileInfo]$lp).Length -gt 512KB) {
            $keep = @([IO.File]::ReadAllLines($lp) | Select-Object -Last 500)
            Write-SafeText $log (($keep -join "`r`n") + "`r`n")
        }
        Add-SafeText $log ("[{0}] {1}`r`n" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message)
    } catch { }   # logging must never stop a backup
}

function Get-StatusKey {
    # A drive's entry in status.json is keyed by its DriveId (or by its letter for a drive that has none).
    param($Entry)
    if ($Entry.DriveId) { return "id:$($Entry.DriveId)" }
    return "letter:$($Entry.Drive)"
}

function Read-StatusDrives {
    # The per-drive results already in status.json (so a drive that is not plugged in now keeps its last result).
    $found = @()
    try {
        $lp = ConvertTo-LongPath "$($script:UserRoot)\status.json"
        if ([IO.File]::Exists($lp)) { $old = [IO.File]::ReadAllText($lp) | ConvertFrom-Json; $found = @(@($old.Drives) | Where-Object { $_ }) }
    } catch { }
    $found      # one object per entry on the pipeline; callers collect with @(...)  (NOT "return , $found" - that wraps the whole list as ONE item)
}

function Write-BackupStatus {
    # Overall result for the desktop icon ("Last backup"). Keeps the per-drive results that are already recorded.
    param([bool]$Ok, [string]$Message, [string]$Drive)
    try {
        Write-SafeText "$($script:UserRoot)\status.json" (([ordered]@{
            Time = (Get-Date -Format 'yyyy-MM-dd HH:mm'); Ok = $Ok; Message = $Message; Drive = $Drive
            Drives = @(Read-StatusDrives)
        } | ConvertTo-Json -Depth 5))
    } catch { }
}

function Write-BackupStatusSet {
    # One entry per drive that was just backed up, merged with the entries already recorded.
    param($Results)     # objects with Drive, DriveId, Ok, Message
    try {
        $now = Get-Date -Format 'yyyy-MM-dd HH:mm'
        $entries = [ordered]@{}
        foreach ($e in @(Read-StatusDrives)) { $entries[(Get-StatusKey $e)] = $e }
        foreach ($r in $Results) {
            $entry = [ordered]@{ DriveId = [string]$r.DriveId; Drive = [string]$r.Drive; Time = $now; Ok = [bool]$r.Ok; Message = [string]$r.Message }
            $entries[(Get-StatusKey $entry)] = $entry
        }
        $failed = @($Results | Where-Object { -not $_.Ok })
        $msg = if ($failed.Count -eq 0) { [string]@($Results)[0].Message } else { (($failed | ForEach-Object { "$($_.Drive) $($_.Message)" }) -join '; ') }
        Write-SafeText "$($script:UserRoot)\status.json" (([ordered]@{
            Time = $now; Ok = ($failed.Count -eq 0); Message = $msg; Drive = [string]@($Results)[0].Drive
            Drives = @($entries.Values)
        } | ConvertTo-Json -Depth 5))
    } catch { }
}

# ---------------------------------------------------------------------------
#  Finding the drives of a backup set (read-only). Several drives can carry the same set ID: use them interchangeably.
# ---------------------------------------------------------------------------
function Get-MarkerIds {
    # The IDs a drive's marker lists. Older single-drive markers have only BackupId; newer ones also have BackupIds.
    param($Marker)
    $ids = @()
    if ($Marker) { $ids += @($Marker.BackupIds); $ids += @($Marker.BackupId) }
    return @($ids | Where-Object { $_ } | ForEach-Object { [string]$_ } | Select-Object -Unique)
}

function Find-BackupDrives {
    # Every connected drive whose marker lists $BackupId. -Candidates lets the tests supply drive letters.
    param([Parameter(Mandatory)][string]$BackupId, [string[]]$Candidates, [string]$SystemDrive = $env:SystemDrive)
    $letters = if ($Candidates) { $Candidates } else { @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=2 OR DriveType=3' | ForEach-Object { $_.DeviceID }) }
    foreach ($l in $letters) {
        if (-not $l -or $l -ieq $SystemDrive) { continue }
        $mp = "$l\.rit-backup\marker.json"
        if (-not [IO.File]::Exists($mp)) { continue }
        try { $m = [IO.File]::ReadAllText($mp) | ConvertFrom-Json } catch { continue }   # a corrupt marker is simply "not ours"
        if ((Get-MarkerIds $m) -contains $BackupId) {
            [pscustomobject]@{ Letter = [string]$l; DriveId = [string]$m.DriveId }
        }
    }
}

# ---------------------------------------------------------------------------
#  Backup state on the drive (detects an interrupted run)
# ---------------------------------------------------------------------------
function Read-BackupState {
    param([string]$Path)
    $lp = ConvertTo-LongPath $Path
    if (-not [IO.File]::Exists($lp)) { return $null }
    try { return ([IO.File]::ReadAllText($lp) | ConvertFrom-Json) }
    catch { return [pscustomobject]@{ Status = 'unreadable' } }   # unreadable = treat as not clean (fail closed)
}

function Get-PendingSourceFiles {
    # Reads robocopy's dry-run log and returns the relative paths of SOURCE files it would copy (new or changed).
    param([string]$Source, [string]$ListFile)
    $lp = ConvertTo-LongPath $ListFile
    $out = New-Object System.Collections.Generic.List[string]
    if (-not [IO.File]::Exists($lp)) { return }
    $prefix = $Source.TrimEnd('\') + '\'
    foreach ($line in [IO.File]::ReadAllLines($lp, [System.Text.Encoding]::Unicode)) {
        $i = $line.LastIndexOf("`t")
        $path = if ($i -ge 0) { $line.Substring($i + 1) } else { $line.Trim() }
        # lines for files that exist only in the backup (extras) start with the DEST path - ignored here
        if ($path.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) -and $path.Length -gt $prefix.Length) {
            $out.Add($path.Substring($prefix.Length))
        }
    }
    # one object per file on the pipeline; callers collect with @(...). (NOT "return , @(...)": that wraps the whole list as ONE item.)
    $out.ToArray()
}

# ---------------------------------------------------------------------------
#  The backup itself
# ---------------------------------------------------------------------------
function Get-BackupBase {
    # Checks the place the backup goes and returns it cleaned up, or throws. Pure string logic: it never touches the disk.
    # Allowed: a drive ("E:"), a folder on a drive ("E:\Backups") or a network folder ("\\server\share\Backups").
    # Refused: anything on the system drive, a network path that points back at this very PC (its C$ share would be the system
    # drive again), relative or odd segments, wildcards and alternate data streams.
    param([string]$Location, [string]$SystemDrive = $env:SystemDrive, [string]$ThisComputer = $env:COMPUTERNAME)
    if ([string]::IsNullOrWhiteSpace($Location)) { throw 'SAFETY: no backup location given.' }
    $b = ($Location -replace '/', '\').Trim().TrimEnd('\')
    $isLocal = $b -match '^[A-Za-z]:(\\[^\\]+)*$'
    $isUnc = $b -match '^\\\\[^\\]+\\[^\\]+(\\[^\\]+)*$'
    if (-not $isLocal -and -not $isUnc) { throw "SAFETY: not a drive, a folder on a drive or a network folder: $Location" }
    $segs = @(($b -replace '^(\\\\|[A-Za-z]:)', '') -split '\\' | Where-Object { $_ -ne '' })
    foreach ($s in $segs) {
        if ($s -eq '.' -or $s -eq '..' -or $s -match '[:*?"<>|\x00-\x1f]' -or $s.EndsWith('.') -or $s -ne $s.Trim()) { throw "SAFETY: unusable backup location: $Location" }
    }
    if ($isLocal) {
        if ($b.Substring(0, 2) -ieq $SystemDrive.Trim().TrimEnd('\')) {
            if ($b.Length -eq 2) { throw "SAFETY: $b is the system drive - never a backup target." }
            throw "SAFETY: $b is on the system drive - never a backup target."
        }
    } else {
        $h = $segs[0]
        $me = "$ThisComputer".Trim()
        if ($h -ieq 'localhost' -or $h -eq '127.0.0.1' -or $h -eq '[::1]' -or ($me -and ($h -ieq $me -or $h.StartsWith("$me.", [StringComparison]::OrdinalIgnoreCase)))) {
            throw "SAFETY: $b is on this PC itself - never a backup target."
        }
    }
    return $b
}

function Invoke-SafeBackup {
    param(
        [Parameter(Mandatory)][string]$SourcePath,
        [Parameter(Mandatory)][string]$DriveRoot,        # where the backup goes: "E:" (a drive), "E:\Backups" or "\\server\share\Backups" - see Get-BackupBase
        [Parameter(Mandatory)][string]$ComputerName,
        [string]$SystemDrive = $env:SystemDrive,
        [string]$Version = '',
        [string[]]$ExcludeFolders = @(),                 # top-level folder NAMES inside the chosen folder to skip (e.g. Videos)
        [string]$DestName = '',                          # folder name to use under RIT-Backup\<PC> instead of the source folder's own name (so two sources called "Documents" never share a folder)
        [string[]]$ExcludeFiles = @(),                   # extra file NAME patterns to skip (e.g. *.ost)
        [string[]]$IncludeFiles = @(),                   # when given, ONLY files matching these NAME patterns are copied
        [scriptblock]$OnFileProgress,
        [int]$RetryCount = 2,
        [int]$RetryWaitSeconds = 5,
        [switch]$SkipCloudOnly                           # do not copy (and so never download) online-only placeholder files
    )
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $res = [pscustomobject]@{
        Ok = $false; Message = ''; RobocopyCode = $null
        Preserved = 0; PreserveSkipped = 0; PreserveErrors = 0; PreviousVersionsSkippedThisRun = $false
    }
    $stateFile = $null; $dirtyForState = $null; $nowUtc = [datetime]::UtcNow
    $armed = $false     # becomes true only after every safety check passed
    # never inherit write permissions from an earlier call: start from the per-user folder only
    $script:SafeWriteRoots = @("$($script:UserRoot)\")
    try {
        # ---- 1. validate everything; refuse (fail closed) on anything odd ----
        $drive = Get-BackupBase $DriveRoot -SystemDrive $SystemDrive
        $src = [IO.Path]::GetFullPath($SourcePath.Trim()).TrimEnd('\')
        if ($src -notmatch '^([A-Za-z]:\\.|\\\\[^\\]+\\[^\\])') { throw "SAFETY: choose a folder, not a whole drive: $SourcePath" }
        if ($ComputerName -notmatch '^[A-Za-z0-9._ -]{1,63}$') { throw "SAFETY: unusable computer name: $ComputerName" }
        $leaf = $src.Substring($src.LastIndexOf('\') + 1)
        if ($DestName) {
            if (-not (Test-SkipFolderName $DestName)) { throw "SAFETY: unusable backup folder name: $DestName" }
            $leaf = $DestName
        }
        if (-not $leaf -or $leaf -eq $script:PreviousFolderName) { throw "SAFETY: unusable folder name: $leaf" }

        $backupRoot = "$drive\RIT-Backup"
        $pcRoot = "$backupRoot\$ComputerName"
        $destRoot = "$pcRoot\$leaf"
        $prevRoot = "$pcRoot\$($script:PreviousFolderName)\$leaf"
        $stateFile = if ($DestName) { "$pcRoot\_state-$DestName.json" } else { "$pcRoot\_state.json" }

        if (Test-PathUnder $src "$drive\") { throw 'SAFETY: the folder to back up is on the backup drive itself.' }
        if (Test-PathUnder $backupRoot $src) { throw 'SAFETY: the backup area is inside the folder to back up.' }
        if (-not [IO.Directory]::Exists($src)) { throw "The folder to back up was not found: $src" }   # after the safety checks on purpose
        if (-not [IO.Directory]::Exists((ConvertTo-LongPath "$drive\"))) { throw "The backup location was not found: $drive" }
        $linkChecks = @($backupRoot, $pcRoot, $destRoot, $prevRoot)
        if ($drive.Length -gt 2) { $linkChecks = @($drive) + $linkChecks }
        foreach ($d in $linkChecks) {
            if (Test-IsReparsePoint $d) { throw "SAFETY: $d is a junction/link - refusing to write through it." }
        }

        # what is NOT copied: the fixed skips of a whole-profile backup + the folders the person chose to skip.
        # Same lists go to the dry-run and the real copy, so previous-version handling matches the copy exactly.
        $skipDirs = @(); $skipFiles = @()
        if (Test-IsProfileRoot $src) {
            $auto = Get-ProfileSkips $src
            $skipDirs += @($auto.Dirs); $skipFiles += @($auto.Files)
        }
        foreach ($n in @($ExcludeFolders)) {
            if ([string]::IsNullOrWhiteSpace($n)) { continue }
            if (-not (Test-SkipFolderName "$n")) { throw "SAFETY: unusable folder to skip: '$n'" }
            $skipDirs += "$src\$n"
        }
        foreach ($f in @($ExcludeFiles)) {
            if ([string]::IsNullOrWhiteSpace($f) -or $f -match '[\\/:"<>|]') { throw "SAFETY: unusable file pattern to skip: $f" }
            $skipFiles += $f
        }
        foreach ($f in @($IncludeFiles)) {
            if ([string]::IsNullOrWhiteSpace($f) -or $f -match '[\\/:"<>|]' -or $f.StartsWith('/') -or $f.StartsWith('-')) { throw "SAFETY: unusable file pattern to copy: $f" }
        }
        if ($RetryCount -lt 0 -or $RetryCount -gt 10) { throw "SAFETY: unusable number of retries: $RetryCount" }
        if ($RetryWaitSeconds -lt 0 -or $RetryWaitSeconds -gt 30) { throw "SAFETY: unusable wait between retries: $RetryWaitSeconds" }

        # From here on, writes are allowed ONLY under the backup area (plus the per-user log folder).
        $script:SafeWriteRoots = @("$($script:UserRoot)\", "$backupRoot\")
        $armed = $true

        # ---- 2. was the last run interrupted? (then some backup files may be partial and must not become "previous versions") ----
        $destExisted = [IO.Directory]::Exists((ConvertTo-LongPath $destRoot))
        $state = Read-BackupState $stateFile
        $dirtySince = $null
        if ($state -and $state.Status -ne 'done') {
            $dirtySince = [datetime]::MinValue
            if ($state.DirtySinceUtc) {
                try { $dirtySince = ([datetime]::Parse([string]$state.DirtySinceUtc, $inv, [Globalization.DateTimeStyles]::RoundtripKind)).ToUniversalTime() } catch { }
            }
        }
        $dirtyForState = if ($dirtySince) { $dirtySince } else { $nowUtc }

        New-SafeDirectory $destRoot
        $saveState = {
            param([string]$Status, $Dirty)
            Write-SafeText $stateFile (([ordered]@{
                Status        = $Status
                DirtySinceUtc = $(if ($Dirty) { ([datetime]$Dirty).ToUniversalTime().ToString('o') } else { $null })
                LastStartedUtc = $nowUtc.ToString('o')
                Version       = $Version
            } | ConvertTo-Json))
        }
        & $saveState 'running' $dirtyForState

        # ---- 3. which source files will robocopy overwrite? (same decision switches as the real copy) ----
        $pending = @()
        if ($destExisted) {
            $listFile = "$($script:UserRoot)\pending-list.txt"
            $lcode = Invoke-SafeRobocopy -Source $src -Dest $destRoot -LogFile $listFile -ExcludeDirs $skipDirs -ExcludeFiles $skipFiles -IncludeFiles $IncludeFiles -SkipCloudOnly:$SkipCloudOnly -ListOnly
            if ($lcode -lt 8) {
                $pending = @(Get-PendingSourceFiles $src $listFile)
            } else {
                $res.PreviousVersionsSkippedThisRun = $true
                Write-BackupLog "WARNING: could not list pending changes (robocopy code $lcode) - previous versions skipped this run."
            }
        }

        # ---- 4. keep the version before it: copy the CURRENT backup file aside before it is overwritten ----
        foreach ($rel in $pending) {
            $destFile = "$destRoot\$rel"
            $ld = ConvertTo-LongPath $destFile
            if (-not [IO.File]::Exists($ld)) { continue }          # brand-new file: nothing to keep
            if ($dirtySince -and (New-Object IO.FileInfo $ld).LastWriteTimeUtc -ge $dirtySince) {
                $res.PreserveSkipped++                              # may be a partial copy from an interrupted run
                continue
            }
            try {
                $prevFile = "$prevRoot\$rel"
                New-SafeDirectory ($prevFile.Substring(0, $prevFile.LastIndexOf('\')))
                Copy-SafeFile $destFile $prevFile
                if ((New-Object IO.FileInfo (ConvertTo-LongPath $prevFile)).Length -ne (New-Object IO.FileInfo $ld).Length) {
                    throw 'copy length mismatch'
                }
                $res.Preserved++
            } catch {
                $res.PreserveErrors++
                Write-BackupLog "WARNING: could not keep the previous version of '$rel': $($_.Exception.Message)"
            }
        }

        # ---- 5. the real copy ----
        Write-BackupLog "Copying '$src' -> '$destRoot' (previous versions kept: $($res.Preserved), skipped: $($res.PreserveSkipped), errors: $($res.PreserveErrors))"
        if ($skipDirs.Count -gt 0) { Write-BackupLog "Not copying these folders: $(($skipDirs | ForEach-Object { $_.Substring($src.Length + 1) }) -join ', ')" }
        $code = Invoke-SafeRobocopy -Source $src -Dest $destRoot -OnFileProgress $OnFileProgress -RetryCount $RetryCount -RetryWaitSeconds $RetryWaitSeconds -LogFile "$destRoot\_last-backup-log.txt" -ExcludeDirs $skipDirs -ExcludeFiles $skipFiles -IncludeFiles $IncludeFiles -SkipCloudOnly:$SkipCloudOnly
        $res.RobocopyCode = $code
        if ($code -ge 8) {
            & $saveState 'incomplete' $dirtyForState
            $res.Message = "Some files could not be copied (robocopy code $code)."
            return $res
        }
        & $saveState 'done' $null
        $res.Ok = $true
        $res.Message = if ($res.PreviousVersionsSkippedThisRun) { 'OK (previous versions skipped this time)' } else { 'OK' }
        return $res
    }
    catch {
        $res.Message = $_.Exception.Message
        try {
            if ($armed -and $stateFile) {   # a failed safety check never writes anything to the drive
                Write-SafeText $stateFile (([ordered]@{ Status = 'incomplete'; DirtySinceUtc = ([datetime]$dirtyForState).ToUniversalTime().ToString('o'); Version = $Version } | ConvertTo-Json))
            }
        } catch { }
        return $res
    }
}

# ---------------------------------------------------------------------------
#  Back up to EVERY connected drive of the set (each drive is independent: own copy, own previous versions, own state)
# ---------------------------------------------------------------------------
function Invoke-BackupSet {
    param(
        [Parameter(Mandatory)][string]$SourcePath,
        [Parameter(Mandatory)][string]$BackupId,
        [Parameter(Mandatory)][string]$ComputerName,
        [string]$Version = '',
        [string[]]$Candidates,
        [string]$SystemDrive = $env:SystemDrive,
        [string[]]$ExcludeFolders = @()
    )
    $found = @(Find-BackupDrives -BackupId $BackupId -Candidates $Candidates -SystemDrive $SystemDrive)
    $results = @()
    foreach ($d in $found) {
        Write-BackupLog "Backing up to $($d.Letter)"
        $r = Invoke-SafeBackup -SourcePath $SourcePath -DriveRoot $d.Letter -ComputerName $ComputerName -SystemDrive $SystemDrive -Version $Version -ExcludeFolders $ExcludeFolders
        $r | Add-Member -NotePropertyName Drive -NotePropertyValue $d.Letter -Force
        $r | Add-Member -NotePropertyName DriveId -NotePropertyValue $d.DriveId -Force
        if ($r.Ok) {
            Write-BackupLog "Finished OK on $($d.Letter) (robocopy exit code $($r.RobocopyCode); previous versions kept: $($r.Preserved))"
        } else {
            Write-BackupLog "ERROR on $($d.Letter): $($r.Message)"
        }
        $results += $r
    }
    if ($results.Count -gt 0) { Write-BackupStatusSet $results }
    return [pscustomobject]@{
        Found   = $found.Count
        AllOk   = (@($results | Where-Object { -not $_.Ok }).Count -eq 0)
        Results = $results
    }
}