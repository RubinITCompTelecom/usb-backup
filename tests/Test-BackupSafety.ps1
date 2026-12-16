<#
.SYNOPSIS
    Safety tests for the USB backup. RUN THIS AFTER EVERY CHANGE to
    "USB Backup Setup\files\BackupCore.ps1" or Backup-ToUsb.ps1.

.DESCRIPTION
    Proves, with real files, the rule the backup is built around:
        the PC's own files are only ever READ - never changed, deleted, moved or created -
        and everything is written inside the backup drive's RIT-Backup folder.
    Also proves the "keep exactly one previous version" behaviour.

    Safe to run anywhere: it works in a temporary folder and uses a temporary
    virtual drive letter (subst) as the "USB drive". It never touches real
    user files or a real USB drive. Needs no admin rights.

    Usage:  powershell -NoProfile -ExecutionPolicy Bypass -File Test-BackupSafety.ps1
    Exit code 0 = every check passed, 1 = something failed.
#>
$ErrorActionPreference = 'Stop'
$filesDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'USB Backup Setup\files'
$corePath = Join-Path $filesDir 'BackupCore.ps1'
$enginePath = Join-Path $filesDir 'Backup-ToUsb.ps1'
$toastPath = Join-Path $filesDir 'Show-Toast.ps1'

$script:Pass = 0; $script:Fail = 0
function Check([string]$Name, [bool]$Condition, [string]$Detail = '') {
    if ($Condition) { $script:Pass++; Write-Host ("  PASS  {0}" -f $Name) -ForegroundColor DarkGreen }
    else { $script:Fail++; Write-Host ("  FAIL  {0}  {1}" -f $Name, $Detail) -ForegroundColor Red }
}
function Section([string]$t) { Write-Host "`n== $t" -ForegroundColor Cyan }
function Throws([scriptblock]$Block) { try { & $Block | Out-Null; return $false } catch { return $true } }

# =============================================================================
Section '1. Static scan: the backup code contains no way to delete / move / rename / edit anything'
# =============================================================================
$forbiddenCommands = @('Remove-Item', 'Move-Item', 'Rename-Item', 'Clear-Content', 'Clear-Item', 'Set-ItemProperty', 'Set-Acl',
    'Invoke-Expression', 'iex', 'Start-Process', 'New-Item', 'Copy-Item', 'Set-Content', 'Add-Content', 'Out-File', 'Tee-Object',
    'rm', 'ri', 'del', 'erase', 'rd', 'rmdir', 'mv', 'mi', 'move', 'ren', 'rni', 'cp', 'cpi', 'copy', 'sc', 'ac', 'ni')
$forbiddenMethods = @('Delete', 'Move', 'MoveTo', 'Replace', 'SetLastWriteTime', 'SetLastWriteTimeUtc', 'SetCreationTime',
    'SetCreationTimeUtc', 'SetLastAccessTime', 'SetLastAccessTimeUtc', 'Encrypt', 'Decrypt', 'CreateSymbolicLink')
$writeOnlyInGuards = @('Copy', 'CopyTo', 'CreateDirectory', 'WriteAllText', 'WriteAllBytes', 'WriteAllLines', 'AppendAllText',
    'AppendAllLines', 'SetAttributes', 'Create', 'OpenWrite')
$guardFunctions = @('New-SafeDirectory', 'Copy-SafeFile', 'Write-SafeText', 'Add-SafeText')
$allowedSwitches = @('/E', '/S', '/XA:O', '/XJ', '/FFT', '/XD', '/XF', '/L', '/FP', '/NS', '/NC', '/NDL', '/NJH', '/NJS', '/NP', '/NFL', '/R:0', '/W:0', '/R:2', '/W:5', '/TEE', '/BYTES', '/R:$RetryCount', '/W:$RetryWaitSeconds')

function Get-EnclosingFunction($Node) {
    $p = $Node.Parent
    while ($p) { if ($p -is [System.Management.Automation.Language.FunctionDefinitionAst]) { return $p.Name }; $p = $p.Parent }
    return '(script)'
}
foreach ($file in $corePath, $enginePath, $toastPath) {
    $name = Split-Path -Leaf $file
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$tokens, [ref]$errors)
    Check "$name parses cleanly" ($errors.Count -eq 0)
    Check "$name is pure ASCII" (@([IO.File]::ReadAllBytes($file) | Where-Object { $_ -gt 127 }).Count -eq 0)

    $cmds = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)
    $badCmd = @($cmds | Where-Object { $forbiddenCommands -contains $_.GetCommandName() } | ForEach-Object { $_.GetCommandName() })
    Check "$name uses no forbidden commands (delete/move/rename/write cmdlets)" ($badCmd.Count -eq 0) ($badCmd -join ',')

    $calls = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] }, $true)
    $badM = @(); $unguarded = @()
    foreach ($c in $calls) {
        $m = "$($c.Member.Value)"
        if ($forbiddenMethods -contains $m) { $badM += $m }
        if ($writeOnlyInGuards -contains $m -and $c.Expression.ToString() -match 'IO\.(File|Directory)' -and $guardFunctions -notcontains (Get-EnclosingFunction $c)) {
            $unguarded += "$m in $(Get-EnclosingFunction $c)"
        }
    }
    Check "$name calls no forbidden .NET methods (Delete/Move/Replace/SetLastWriteTime...)" ($badM.Count -eq 0) ($badM -join ',')
    Check "$name writes with .NET file calls ONLY inside the guarded functions" ($unguarded.Count -eq 0) ($unguarded -join '; ')

    $rc = @($cmds | Where-Object { $_.GetCommandName() -match '^robocopy(\.exe)?$' })
    $rcOutside = @($rc | Where-Object { (Get-EnclosingFunction $_) -ne 'Invoke-SafeRobocopy' })
    Check "$name runs robocopy ONLY inside Invoke-SafeRobocopy" ($rcOutside.Count -eq 0)

    $badSw = @()
    foreach ($t in $tokens) {
        if ($t.Kind -in 'StringLiteral', 'StringExpandable') {
            $v = "$($t.Value)"
            if ($v -match '^/[A-Za-z]' -and $allowedSwitches -notcontains $v -and $v -notmatch '^/UNILOG:') { $badSw += $v }
        }
    }
    Check "$name uses only the approved robocopy switches (no /MOV /MIR /PURGE /M /A+ ...)" ($badSw.Count -eq 0) ($badSw -join ',')
}

# =============================================================================
# Test fixtures: a fake PC folder, a fake USB drive (virtual drive letter), a folder outside everything
# =============================================================================
. $corePath
$inv = [Globalization.CultureInfo]::InvariantCulture
$root = Join-Path ([IO.Path]::GetTempPath()) ('rit-safety-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$pcDir = "$root\PC files"; $srcDir = "$pcDir\My Documents"; $driveDir = "$root\fake usb"; $userDir = "$root\userdata"; $outside = "$root\outside"
New-Item -ItemType Directory $srcDir, $driveDir, $userDir, $outside -Force | Out-Null
$letter = (90..68 | ForEach-Object { [char]$_ + ':' } | Where-Object { -not (Test-Path "$_\") -and (@([IO.DriveInfo]::GetDrives().Name) -notcontains "$_\") } | Select-Object -First 1)
if (-not $letter) { throw 'no free drive letter for the virtual test drive' }
& subst.exe $letter $driveDir | Out-Null
$he = -join ([char[]](0x05E9, 0x05DC, 0x05D5, 0x05DD))   # a Hebrew word, built from code points (this file stays ASCII)
$pc = 'TESTPC'
$dest = "$letter\RIT-Backup\$pc\My Documents"
$prev = "$letter\RIT-Backup\$pc\_Previous Versions\My Documents"
$state = "$letter\RIT-Backup\$pc\_state.json"

function Get-TreeSnapshot([string]$Dir) {
    # everything that could change: names, sizes, timestamps, attributes, content hash. Junctions are listed, never followed.
    $lp = ConvertTo-LongPath $Dir
    $items = New-Object System.Collections.Generic.List[string]
    $sha = [Security.Cryptography.SHA256]::Create()
    $stack = New-Object System.Collections.Generic.Stack[string]; $stack.Push($lp)
    while ($stack.Count -gt 0) {
        $d = $stack.Pop()
        $di = New-Object IO.DirectoryInfo $d
        $items.Add("D|$($d.Substring($lp.Length))|$([int]$di.Attributes)|$($di.LastWriteTimeUtc.Ticks)")
        foreach ($e in [IO.Directory]::EnumerateFileSystemEntries($d)) {
            $rel = $e.Substring($lp.Length)
            if ([IO.Directory]::Exists($e)) {
                if (([IO.File]::GetAttributes($e) -band [IO.FileAttributes]::ReparsePoint) -ne 0) { $items.Add("J|$rel"); continue }
                $stack.Push($e)
            } else {
                $fi = New-Object IO.FileInfo $e
                $hash = try { $fs = [IO.File]::Open($e, 'Open', 'Read', 'ReadWrite'); try { [BitConverter]::ToString($sha.ComputeHash($fs)) } finally { $fs.Dispose() } } catch { 'UNREADABLE' }
                $items.Add("F|$rel|$($fi.Length)|$($fi.LastWriteTimeUtc.Ticks)|$([int]$fi.Attributes)|$hash")
            }
        }
    }
    return (($items | Sort-Object) -join "`n")
}
function Get-DestSnapshot([string]$Dir) {
    # the backup's own log is rewritten on every run, so it is excluded from "did the backup change" comparisons
    return ((Get-TreeSnapshot $Dir) -split "`n" | Where-Object { $_ -notlike '*_last-backup-log.txt*' -and $_ -notlike 'D||*' }) -join "`n"
}
function Get-AllFilePaths([string]$Dir) {
    # long-path-safe recursive file list (Get-ChildItem cannot read paths over 260 characters)
    return @((Get-TreeSnapshot $Dir) -split "`n" | Where-Object { $_ -like 'F|*' } | ForEach-Object { ($_ -split '\|')[1] })
}
function Set-TestFile([string]$Path, [string]$Content, [datetime]$Time) {
    $lp = ConvertTo-LongPath $Path
    $dirp = $Path.Substring(0, $Path.LastIndexOf('\')); [void][IO.Directory]::CreateDirectory((ConvertTo-LongPath $dirp))
    if ([IO.File]::Exists($lp)) { [IO.File]::SetAttributes($lp, [IO.FileAttributes]::Normal) }
    [IO.File]::WriteAllText($lp, $Content)
    [IO.File]::SetLastWriteTime($lp, $Time)
}
function Read-TestFile([string]$Path) {
    $lp = ConvertTo-LongPath $Path
    if ([IO.File]::Exists($lp)) { return [IO.File]::ReadAllText($lp) } else { return $null }
}
function Invoke-Run {
    # one backup run; also proves the PC folder and the outside folder did not change by a single byte/attribute/timestamp
    param([string]$Label, [switch]$SkipSourceCheck)
    $b1 = Get-TreeSnapshot $pcDir; $o1 = Get-TreeSnapshot $outside
    $r = Invoke-SafeBackup -SourcePath $srcDir -DriveRoot $letter -ComputerName $pc -SystemDrive 'C:' -Version 'test'
    $b2 = Get-TreeSnapshot $pcDir; $o2 = Get-TreeSnapshot $outside
    if (-not $SkipSourceCheck) {
        Check "[$Label] PC folder is byte-for-byte, timestamp-for-timestamp unchanged" ($b1 -eq $b2)
        Check "[$Label] folder outside the backup is untouched" ($o1 -eq $o2)
    }
    return $r
}
$t = Get-Date
$script:ExtraDrives = @()
try {
    Initialize-BackupCore -UserDataDir $userDir

    # =========================================================================
    Section '2. The guard refuses every write outside the backup area'
    # =========================================================================
    $script:SafeWriteRoots = @("$userDir\", "$letter\RIT-Backup\")
    $bad = @('C:\Windows\System32\x.txt', "$srcDir\a.txt", "$letter\RIT-Backup\..\Windows\x.txt", "$letter\RIT-Backup\.\x", "$letter\RIT-BackupX\x.txt",
        "$letter\other\x.txt", '\\server\share\x.txt', "$letter\RIT-Backup\f.txt:stream", "\\?\$letter\RIT-Backup\x", '', 'relative\path.txt', "$letter\")
    foreach ($p in $bad) { Check "guard refuses: '$p'" (Throws { Assert-SafeWritePath $p }) }
    Check 'guard allows a file inside the backup area' (-not (Throws { Assert-SafeWritePath "$letter\RIT-Backup\$pc\x.txt" }))
    Check 'guard allows the per-user log folder' (-not (Throws { Assert-SafeWritePath "$userDir\backup.log" }))
    # fixtures that make every forbidden operation below GENUINELY POSSIBLE, so a refusal can only come from the guard
    # (an earlier version of this test passed for the wrong reason: the copy would have failed anyway - found by mutation testing)
    Set-TestFile "$srcDir\guard.txt" 'x' $t.AddDays(-3)
    [void][IO.Directory]::CreateDirectory("$letter\RIT-Backup")
    [IO.File]::WriteAllText("$letter\RIT-Backup\g.txt", 'inside the backup area')
    Check 'Copy-SafeFile refuses PC file -> backup area (never reads PC files)' (Throws { Copy-SafeFile "$srcDir\guard.txt" "$letter\RIT-Backup\g2.txt" })
    Check '... and nothing was created in the backup area' (-not (Test-Path "$letter\RIT-Backup\g2.txt"))
    Check 'Copy-SafeFile refuses backup area -> PC folder' (Throws { Copy-SafeFile "$letter\RIT-Backup\g.txt" "$srcDir\g.txt" })
    Check '... and nothing was created in the PC folder' (-not (Test-Path "$srcDir\g.txt"))
    Check 'New-SafeDirectory refuses a PC path' (Throws { New-SafeDirectory "$srcDir\newfolder" })
    Check 'Write-SafeText refuses a PC path' (Throws { Write-SafeText "$srcDir\n.txt" 'x' })
    Check 'Invoke-SafeRobocopy refuses a PC folder as destination' (Throws { Invoke-SafeRobocopy -Source "$letter\RIT-Backup" -Dest $srcDir -LogFile "$userDir\l.txt" })
    Check 'Invoke-SafeRobocopy refuses destination inside source' (Throws { Invoke-SafeRobocopy -Source "$letter\RIT-Backup" -Dest "$letter\RIT-Backup\x" -LogFile "$userDir\l.txt" })
    Check 'nothing was created in the PC folder by those attempts' (-not (Test-Path "$srcDir\newfolder") -and -not (Test-Path "$srcDir\g.txt") -and -not (Test-Path "$srcDir\n.txt"))
    Remove-Item "$srcDir\guard.txt" -Force
    Remove-Item "$letter\RIT-Backup" -Recurse -Force      # back to an empty drive for section 3
    Check 'Test-PathUnder: prefix trick "RIT-BackupX" is not inside "RIT-Backup"' (-not (Test-PathUnder "$letter\RIT-BackupX\a" "$letter\RIT-Backup"))

    # =========================================================================
    Section '3. Invoke-SafeBackup refuses unsafe set-ups and leaves no trace'
    # =========================================================================
    Set-TestFile "$srcDir\a.txt" 'hello v1' $t.AddDays(-10)
    $sysHadFolder = Test-Path 'C:\RIT-Backup'
    $r = Invoke-SafeBackup -SourcePath $srcDir -DriveRoot 'C:' -ComputerName $pc -SystemDrive 'C:'
    Check 'system drive as the target is refused' (-not $r.Ok -and $r.Message -like 'SAFETY*') $r.Message
    Check 'nothing was created on the system drive' ((Test-Path 'C:\RIT-Backup') -eq $sysHadFolder)
    $r = Invoke-SafeBackup -SourcePath "$letter\somefolder" -DriveRoot $letter -ComputerName $pc -SystemDrive 'C:'
    Check 'a source folder ON the backup drive is refused' (-not $r.Ok -and $r.Message -like 'SAFETY*') $r.Message
    $r = Invoke-SafeBackup -SourcePath 'C:\' -DriveRoot $letter -ComputerName $pc -SystemDrive 'C:'
    Check 'a whole drive as the source is refused' (-not $r.Ok -and $r.Message -like 'SAFETY*') $r.Message
    $r = Invoke-SafeBackup -SourcePath $srcDir -DriveRoot 'E' -ComputerName $pc -SystemDrive 'C:'
    Check 'a bad drive letter is refused' (-not $r.Ok -and $r.Message -like 'SAFETY*') $r.Message
    $r = Invoke-SafeBackup -SourcePath $srcDir -DriveRoot $letter -ComputerName '..\evil' -SystemDrive 'C:'
    Check 'a computer name containing path characters is refused' (-not $r.Ok -and $r.Message -like 'SAFETY*') $r.Message
    $r = Invoke-SafeBackup -SourcePath "$root\does not exist" -DriveRoot $letter -ComputerName $pc -SystemDrive 'C:'
    Check 'a missing source folder is reported, not guessed' (-not $r.Ok -and $r.Message -like '*not found*') $r.Message
    Check 'none of the refusals wrote anything to the backup drive' (@(Get-ChildItem $driveDir -Force).Count -eq 0)

    # the system-drive rule on its own (source is NOT on that drive, so no other check can be what refuses it)
    $r = Invoke-SafeBackup -SourcePath $srcDir -DriveRoot $letter -ComputerName $pc -SystemDrive $letter
    Check 'the system-drive rule alone refuses (drive declared as the system drive)' (-not $r.Ok -and $r.Message -like '*system drive*') $r.Message
    Check '... and nothing was written to it' (@(Get-ChildItem $driveDir -Force).Count -eq 0)

    # a backup folder that is secretly a link to somewhere else: must refuse, must not write through it
    $decoy = "$root\decoy"; New-Item -ItemType Directory $decoy | Out-Null
    & cmd.exe /c mklink /J "$driveDir\RIT-Backup" $decoy | Out-Null
    Check 'fixture: RIT-Backup really is a junction' (Test-IsReparsePoint "$letter\RIT-Backup")
    $r = Invoke-SafeBackup -SourcePath $srcDir -DriveRoot $letter -ComputerName $pc -SystemDrive 'C:'
    Check 'a RIT-Backup folder that is a junction is refused' (-not $r.Ok -and $r.Message -like '*junction*') $r.Message
    Check '... and nothing was written through the link' (@(Get-ChildItem $decoy -Force -Recurse).Count -eq 0)
    & cmd.exe /c rmdir "$driveDir\RIT-Backup" | Out-Null
    Check 'fixture removed; drive is empty again' (@(Get-ChildItem $driveDir -Force).Count -eq 0)

    # =========================================================================
    Section '4. Full life cycle: backups, changes, previous versions'
    # =========================================================================
    Set-TestFile "$srcDir\sub dir\b.txt" 'bee v1' $t.AddDays(-10)
    Set-TestFile "$srcDir\$he doc.txt" 'hebrew v1' $t.AddDays(-10)
    Set-TestFile "$srcDir\ro.txt" 'readonly v1' $t.AddDays(-10); [IO.File]::SetAttributes("$srcDir\ro.txt", 'ReadOnly')
    Set-TestFile "$srcDir\hid.txt" 'hidden v1' $t.AddDays(-10); [IO.File]::SetAttributes("$srcDir\hid.txt", 'Hidden')
    [void][IO.Directory]::CreateDirectory("$srcDir\empty folder")
    $big = New-Object byte[] 3MB; (New-Object Random 42).NextBytes($big); [IO.File]::WriteAllBytes("$srcDir\big.bin", $big); [IO.File]::SetLastWriteTime("$srcDir\big.bin", $t.AddDays(-10))
    $deep = "$srcDir\" + ((1..7 | ForEach-Object { 'd' * 45 }) -join '\')
    Set-TestFile "$deep\long path file.txt" 'long v1' $t.AddDays(-10)
    Check 'fixture: the long-path file really is over 260 characters' (("$deep\long path file.txt").Length -gt 260)
    Set-TestFile "$outside\secret.txt" 'must never be touched or copied' $t.AddDays(-30)
    & cmd.exe /c mklink /J "$srcDir\junction" "$outside" | Out-Null

    $r = Invoke-Run 'run 1: first backup'
    Check 'run 1 succeeds' $r.Ok $r.Message
    Check 'run 1: files, Hebrew name, hidden/read-only, big and long-path files are all in the backup' ((Read-TestFile "$dest\a.txt") -eq 'hello v1' -and (Read-TestFile "$dest\sub dir\b.txt") -eq 'bee v1' -and (Read-TestFile "$dest\$he doc.txt") -eq 'hebrew v1' -and (Read-TestFile "$dest\ro.txt") -eq 'readonly v1' -and (Read-TestFile "$dest\hid.txt") -eq 'hidden v1' -and (Read-TestFile "$dest\$((1..7 | ForEach-Object { 'd' * 45 }) -join '\')\long path file.txt") -eq 'long v1')
    Check 'run 1: the big file is identical (hash)' ((Get-FileHash "$dest\big.bin").Hash -eq (Get-FileHash "$srcDir\big.bin").Hash)
    Check 'run 1: the empty folder was copied' (Test-Path "$dest\empty folder")
    Check 'run 1: the junction was NOT followed (outside content not copied)' (-not (Test-Path "$dest\junction\secret.txt") -and -not (Test-Path "$dest\secret.txt"))
    Check 'run 1: no previous versions exist yet' (-not (Test-Path $prev))
    Check 'run 1: state is "done"' ((Get-Content $state -Raw | ConvertFrom-Json).Status -eq 'done')
    $topLevel = @(Get-ChildItem $driveDir -Force | ForEach-Object Name)
    Check 'the drive holds ONLY the RIT-Backup folder' ($topLevel.Count -eq 1 -and $topLevel[0] -eq 'RIT-Backup') ($topLevel -join ',')
    $pcLevel = @(Get-ChildItem "$driveDir\RIT-Backup\$pc" -Force | ForEach-Object Name | Sort-Object)
    Check 'inside the PC folder: only the backup, the state file (and later the previous versions)' (($pcLevel -join '|') -eq '_state.json|My Documents') ($pcLevel -join '|')

    $before = Get-DestSnapshot $dest
    $r = Invoke-Run 'run 2: nothing changed'
    Check 'run 2 succeeds and keeps no previous versions' ($r.Ok -and $r.Preserved -eq 0 -and -not (Test-Path $prev)) $r.Message
    Check 'run 2: the backup copy did not change' ($before -eq (Get-DestSnapshot $dest))

    Set-TestFile "$srcDir\a.txt" 'hello v2 - changed' $t.AddDays(-9)
    $r = Invoke-Run 'run 3: a.txt changed once'
    Check 'run 3: backup has v2, previous version is v1' ((Read-TestFile "$dest\a.txt") -eq 'hello v2 - changed' -and (Read-TestFile "$prev\a.txt") -eq 'hello v1') "dest=$(Read-TestFile "$dest\a.txt") prev=$(Read-TestFile "$prev\a.txt")"
    Check 'run 3: exactly one previous version was kept' ($r.Preserved -eq 1) "Preserved=$($r.Preserved)"
    Check 'run 3: unchanged files got no previous version' (-not (Test-Path "$prev\sub dir\b.txt") -and -not (Test-Path "$prev\ro.txt"))

    Set-TestFile "$srcDir\a.txt" 'hello v3 - changed again' $t.AddDays(-8)
    $r = Invoke-Run 'run 4: a.txt changed again'
    Check 'run 4: backup has v3 and ONLY ONE previous version (v2) - v1 is gone from previous' ((Read-TestFile "$dest\a.txt") -eq 'hello v3 - changed again' -and (Read-TestFile "$prev\a.txt") -eq 'hello v2 - changed') "prev=$(Read-TestFile "$prev\a.txt")"
    Check 'run 4: there is just one copy of a.txt under Previous Versions' (@(Get-ChildItem "$prev" -Recurse -File -Filter 'a*').Count -eq 1)

    Set-TestFile "$srcDir\a.txt" 'v4 between runs' $t.AddDays(-7); Set-TestFile "$srcDir\a.txt" 'v5 between runs - the last one' $t.AddDays(-6)
    $r = Invoke-Run 'run 5: two edits between backups'
    Check 'run 5: previous version = the last BACKED-UP version (v3), backup = latest (v5)' ((Read-TestFile "$dest\a.txt") -eq 'v5 between runs - the last one' -and (Read-TestFile "$prev\a.txt") -eq 'hello v3 - changed again')

    Set-TestFile "$srcDir\c-new.txt" 'brand new' $t.AddDays(-1)
    $r = Invoke-Run 'run 6: a brand-new file'
    Check 'run 6: new file backed up, no previous version for it' ((Read-TestFile "$dest\c-new.txt") -eq 'brand new' -and -not (Test-Path "$prev\c-new.txt"))

    $gone = "$srcDir\sub dir\b.txt"; [IO.File]::Delete($gone)
    $prevB = Get-TreeSnapshot $prev
    $r = Invoke-Run 'run 7: a file deleted on the PC'
    Check 'run 7: the deleted file is STILL in the backup (nothing is ever deleted)' ((Read-TestFile "$dest\sub dir\b.txt") -eq 'bee v1')
    Check 'run 7: previous versions untouched' ($prevB -eq (Get-TreeSnapshot $prev))

    Set-TestFile "$srcDir\a.txt" 'OLD version restored by the user' $t.AddDays(-400)
    $r = Invoke-Run 'run 8: user restored an OLDER document (older timestamp)'
    Check 'run 8: an older-dated source file IS backed up (the PC is the source of truth)' ((Read-TestFile "$dest\a.txt") -eq 'OLD version restored by the user' -and (Read-TestFile "$prev\a.txt") -eq 'v5 between runs - the last one')

    [IO.File]::SetAttributes("$srcDir\ro.txt", 'Normal'); Set-TestFile "$srcDir\ro.txt" 'readonly v2' $t.AddDays(-5); [IO.File]::SetAttributes("$srcDir\ro.txt", 'ReadOnly')
    $r = Invoke-Run 'run 9: read-only file changed'
    Check 'run 9: read-only file updated in backup, old one kept' ($r.Ok -and (Read-TestFile "$dest\ro.txt") -eq 'readonly v2' -and (Read-TestFile "$prev\ro.txt") -eq 'readonly v1') $r.Message
    [IO.File]::SetAttributes("$srcDir\ro.txt", 'Normal'); Set-TestFile "$srcDir\ro.txt" 'readonly v3' $t.AddDays(-4); [IO.File]::SetAttributes("$srcDir\ro.txt", 'ReadOnly')
    $r = Invoke-Run 'run 10: read-only file changed again (previous copy is itself read-only)'
    Check 'run 10: replacing a read-only previous copy works' ($r.Ok -and (Read-TestFile "$prev\ro.txt") -eq 'readonly v2' -and (Read-TestFile "$dest\ro.txt") -eq 'readonly v3') $r.Message

    Set-TestFile "$deep\long path file.txt" 'long v2' $t.AddDays(-3); Set-TestFile "$srcDir\$he doc.txt" 'hebrew v2' $t.AddDays(-3)
    $r = Invoke-Run 'run 11: long-path and Hebrew-named files changed'
    $longRel = (1..7 | ForEach-Object { 'd' * 45 }) -join '\'
    Check 'run 11: previous versions of the long-path and Hebrew-named files kept' ($r.Ok -and (Read-TestFile "$prev\$longRel\long path file.txt") -eq 'long v1' -and (Read-TestFile "$prev\$he doc.txt") -eq 'hebrew v1') $r.Message

    # many files change in ONE run (guards against list-handling bugs that only show with 2+ files)
    $many = 1..6 | ForEach-Object { "many $_.txt" }
    foreach ($m in $many) { Set-TestFile "$srcDir\$m" "$m v1" $t.AddDays(-20) }
    $r = Invoke-Run 'run 11b: six new files'
    foreach ($m in $many) { Set-TestFile "$srcDir\$m" "$m v2 changed" $t.AddDays(-19) }
    $r = Invoke-Run 'run 11c: all six changed in one run'
    $okMany = $r.Ok -and $r.Preserved -eq 6
    foreach ($m in $many) { if ((Read-TestFile "$prev\$m") -ne "$m v1" -or (Read-TestFile "$dest\$m") -ne "$m v2 changed") { $okMany = $false } }
    Check 'run 11c: all six files kept their previous version (v1) and the backup has v2' $okMany "Preserved=$($r.Preserved)"

    # =========================================================================
    Section '5. Interrupted backup (USB unplugged mid-copy): partial files must never become the "previous version"'
    # =========================================================================
    Set-TestFile "$srcDir\a.txt" 'a final good content' $t.AddDays(-2)
    # simulate: the last run died while copying a.txt -> state still "running", a.txt in the backup is a truncated copy stamped "now"
    $keepPrev = Read-TestFile "$prev\a.txt"
    Write-SafeText $state (([ordered]@{ Status = 'running'; DirtySinceUtc = [datetime]::UtcNow.AddHours(-1).ToString('o') } | ConvertTo-Json))
    [IO.File]::SetAttributes("$dest\a.txt", 'Normal'); [IO.File]::WriteAllText("$dest\a.txt", 'PART'); [IO.File]::SetLastWriteTimeUtc("$dest\a.txt", [datetime]::UtcNow)
    $r = Invoke-Run 'run 12: after an interrupted run'
    Check 'run 12: the truncated copy was repaired (backup now has the full file)' ((Read-TestFile "$dest\a.txt") -eq 'a final good content')
    Check 'run 12: the truncated copy did NOT replace the previous version' ((Read-TestFile "$prev\a.txt") -eq $keepPrev -and (Read-TestFile "$prev\a.txt") -ne 'PART') "prev=$(Read-TestFile "$prev\a.txt")"
    Check 'run 12: it reported that it skipped keeping a previous version' ($r.PreserveSkipped -ge 1)
    Check 'run 12: state is "done" again' ((Get-Content $state -Raw | ConvertFrom-Json).Status -eq 'done')
    Set-TestFile "$srcDir\a.txt" 'after recovery' $t.AddDays(-1)
    $r = Invoke-Run 'run 13: normal change after recovery'
    Check 'run 13: previous versions work normally again' ((Read-TestFile "$prev\a.txt") -eq 'a final good content' -and (Read-TestFile "$dest\a.txt") -eq 'after recovery')

    Write-SafeText $state '{ this is not json'
    Set-TestFile "$srcDir\a.txt" 'after corrupt state' $t
    $r = Invoke-Run 'run 14: corrupt state file'
    Check 'run 14: a corrupt state file fails SAFE (backup still made, no previous version overwritten)' ($r.Ok -and (Read-TestFile "$dest\a.txt") -eq 'after corrupt state' -and (Read-TestFile "$prev\a.txt") -eq 'a final good content') $r.Message
    Check 'run 14: state is repaired' ((Get-Content $state -Raw | ConvertFrom-Json).Status -eq 'done')

    # =========================================================================
    Section '6. A locked (in use) file: the rest is backed up, nothing on the PC is touched, the next run completes it'
    # =========================================================================
    Set-TestFile "$srcDir\locked.txt" 'locked v1' $t.AddDays(-2)
    $lockFs = [IO.File]::Open("$srcDir\locked.txt", 'Open', 'ReadWrite', 'None')
    Set-TestFile "$srcDir\other.txt" 'other file' $t.AddDays(-2)
    $b1 = Get-TreeSnapshot $pcDir
    $r = Invoke-SafeBackup -SourcePath $srcDir -DriveRoot $letter -ComputerName $pc -SystemDrive 'C:' -Version 'test'
    $b2 = Get-TreeSnapshot $pcDir
    $lockFs.Dispose()
    Check 'locked run: reported as not complete' (-not $r.Ok -and $r.RobocopyCode -ge 8) "code=$($r.RobocopyCode)"
    Check 'locked run: the other files were still backed up' ((Read-TestFile "$dest\other.txt") -eq 'other file')
    Check 'locked run: PC folder unchanged (the lock held a handle, nothing else)' ($b1 -eq $b2)
    Check 'locked run: state is "incomplete" (so the next run is careful)' ((Get-Content $state -Raw | ConvertFrom-Json).Status -eq 'incomplete')
    $r = Invoke-Run 'run 16: after the lock is released'
    Check 'run 16: locked file now backed up, state back to done' ($r.Ok -and (Read-TestFile "$dest\locked.txt") -eq 'locked v1' -and (Get-Content $state -Raw | ConvertFrom-Json).Status -eq 'done') $r.Message

    # =========================================================================
    Section '7. Backup sets: several drives used interchangeably'
    # =========================================================================
    # --- the installer's marker merge: it may only ever ADD an ID to a drive, never drop one (pure function, no disk) ---
    $installerTokens = $null; $installerErrors = $null
    $installerAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $filesDir 'Install-UsbBackup.ps1'), [ref]$installerTokens, [ref]$installerErrors)
    $mergeDef = $installerAst.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Merge-MarkerIds' }, $true)
    Check 'the installer defines Merge-MarkerIds' ($null -ne $mergeDef)
    . ([scriptblock]::Create($mergeDef.Extent.Text))
    $SET = [guid]::NewGuid().ToString(); $OTHER = [guid]::NewGuid().ToString(); $THIRD = [guid]::NewGuid().ToString()
    $m1 = Merge-MarkerIds -Existing $null -SetId $SET -ComputerName 'PC1'
    Check 'a fresh drive gets the set ID and its own DriveId' ($m1.BackupId -eq $SET -and @($m1.BackupIds) -contains $SET -and $m1.DriveId.Length -ge 32)
    $legacy = [pscustomobject]@{ BackupId = $OTHER; ComputerName = 'OLDPC'; CreatedUtc = '2026-01-01T00:00:00Z' }
    $m2 = Merge-MarkerIds -Existing $legacy -SetId $SET -ComputerName 'PC1'
    Check 'a drive that already belongs to another set KEEPS that set and joins ours' (@($m2.BackupIds) -contains $OTHER -and @($m2.BackupIds) -contains $SET -and $m2.BackupId -eq $OTHER -and $m2.ComputerName -eq 'OLDPC' -and $m2.CreatedUtc -eq '2026-01-01T00:00:00Z')
    $m3 = Merge-MarkerIds -Existing ([pscustomobject]$m2) -SetId $SET -ComputerName 'PC1'
    Check 'joining a set twice changes nothing (same IDs, same DriveId)' ((@($m3.BackupIds) -join ',') -eq (@($m2.BackupIds) -join ',') -and $m3.DriveId -eq $m2.DriveId)
    $m4 = Merge-MarkerIds -Existing ([pscustomobject]@{ BackupId = $OTHER; BackupIds = @($OTHER, $THIRD); DriveId = 'keep-me' }) -SetId $SET -ComputerName 'PC1'
    Check 'a drive in two other sets keeps both and gets ours; its DriveId is kept' (@($m4.BackupIds).Count -eq 3 -and @($m4.BackupIds) -contains $OTHER -and @($m4.BackupIds) -contains $THIRD -and @($m4.BackupIds) -contains $SET -and $m4.DriveId -eq 'keep-me')

    # --- fake drives: A (old marker format), B (new format, member of two sets), C (someone else's), D (no marker), E (corrupt marker) ---
    function New-FakeDrive([string]$Name) {
        $dir = "$root\$Name"; New-Item -ItemType Directory $dir -Force | Out-Null
        $l = (90..68 | ForEach-Object { [char]$_ + ':' } | Where-Object { -not (Test-Path "$_\") -and (@([IO.DriveInfo]::GetDrives().Name) -notcontains "$_\") } | Select-Object -First 1)
        & subst.exe $l $dir | Out-Null
        $script:ExtraDrives += $l
        return @{ Letter = $l; Dir = $dir }
    }
    function Set-TestMarker($Drive, $Obj, [string]$RawText) {
        [void][IO.Directory]::CreateDirectory("$($Drive.Letter)\.rit-backup")
        $text = if ($RawText) { $RawText } else { $Obj | ConvertTo-Json -Depth 4 }
        [IO.File]::WriteAllText("$($Drive.Letter)\.rit-backup\marker.json", $text)
    }
    $dA = New-FakeDrive 'usbA'; $dB = New-FakeDrive 'usbB'; $dC = New-FakeDrive 'usbC'; $dD = New-FakeDrive 'usbD'; $dE = New-FakeDrive 'usbE'
    Set-TestMarker $dA @{ BackupId = $SET }
    Set-TestMarker $dB @{ BackupId = $OTHER; BackupIds = @($OTHER, $SET); DriveId = 'drive-B' }
    Set-TestMarker $dC @{ BackupId = $OTHER; BackupIds = @($OTHER); DriveId = 'drive-C' }
    Set-TestMarker $dE $null '{ this marker is corrupt'
    $cands = @($dA.Letter, $dB.Letter, $dC.Letter, $dD.Letter, $dE.Letter)
    $found = @(Find-BackupDrives -BackupId $SET -Candidates $cands -SystemDrive 'C:')
    Check 'finds exactly the two drives that list this set (old AND new marker formats)' ($found.Count -eq 2 -and ($found.Letter -contains $dA.Letter) -and ($found.Letter -contains $dB.Letter)) (($found.Letter) -join ',')
    Check 'ignores a drive from another set, a drive with no marker, and a corrupt marker' (-not ($found.Letter -contains $dC.Letter) -and -not ($found.Letter -contains $dD.Letter) -and -not ($found.Letter -contains $dE.Letter))
    Check 'a drive declared as the system drive is never used' (@(Find-BackupDrives -BackupId $SET -Candidates @($dA.Letter) -SystemDrive $dA.Letter).Count -eq 0)

    # --- a small PC folder and a run helper that proves the PC is untouched every time ---
    $pc2 = "$root\PC files 2"; $src2 = "$pc2\Docs"
    Set-TestFile "$src2\a.txt" 'set v1' $t.AddDays(-10); Set-TestFile "$src2\sub dir\b.txt" 'bee v1' $t.AddDays(-10)
    function Invoke-SetRun([string]$Label, [string[]]$Plugged) {
        $b1 = Get-TreeSnapshot $pc2; $o1 = Get-TreeSnapshot $outside
        $r = Invoke-BackupSet -SourcePath $src2 -BackupId $SET -ComputerName $pc -Version 'test' -Candidates $Plugged -SystemDrive 'C:'
        Check "[$Label] PC folder unchanged" ($b1 -eq (Get-TreeSnapshot $pc2))
        Check "[$Label] folder outside unchanged" ($o1 -eq (Get-TreeSnapshot $outside))
        return $r
    }
    $cBefore = Get-TreeSnapshot $dC.Dir; $dBefore = Get-TreeSnapshot $dD.Dir; $eBefore = Get-TreeSnapshot $dE.Dir
    $r = Invoke-SetRun 'set 1: A and B both plugged in (plus three unrelated drives)' $cands
    Check 'set 1: found and backed up exactly 2 drives, all OK' ($r.Found -eq 2 -and $r.AllOk -and @($r.Results).Count -eq 2) "found=$($r.Found)"
    $pathA = "$($dA.Letter)\RIT-Backup\$pc\Docs"; $pathB = "$($dB.Letter)\RIT-Backup\$pc\Docs"
    Check 'set 1: both drives hold a full, independent copy' ((Read-TestFile "$pathA\a.txt") -eq 'set v1' -and (Read-TestFile "$pathB\a.txt") -eq 'set v1' -and (Read-TestFile "$pathA\sub dir\b.txt") -eq 'bee v1' -and (Read-TestFile "$pathB\sub dir\b.txt") -eq 'bee v1')
    Check 'set 1: the unrelated drives (other set / no marker / corrupt marker) were not touched at all' ($cBefore -eq (Get-TreeSnapshot $dC.Dir) -and $dBefore -eq (Get-TreeSnapshot $dD.Dir) -and $eBefore -eq (Get-TreeSnapshot $dE.Dir) -and -not (Test-Path "$($dC.Letter)\RIT-Backup") -and -not (Test-Path "$($dD.Letter)\RIT-Backup"))
    $st = Get-Content "$userDir\status.json" -Raw | ConvertFrom-Json
    Check 'set 1: status.json records each drive separately' (@($st.Drives).Count -eq 2 -and @($st.Drives | Where-Object { $_.Ok }).Count -eq 2)

    Set-TestFile "$src2\a.txt" 'set v2 - changed' $t.AddDays(-9)
    $r = Invoke-SetRun 'set 2: only drive A is plugged in (B is in the drawer)' @($dA.Letter, $dC.Letter, $dD.Letter)
    $prevA = "$($dA.Letter)\RIT-Backup\$pc\_Previous Versions\Docs\a.txt"
    Check 'set 2: drive A got v2 and kept v1 as its previous version' ((Read-TestFile "$pathA\a.txt") -eq 'set v2 - changed' -and (Read-TestFile $prevA) -eq 'set v1')
    Check 'set 2: drive B (not plugged in) is exactly as it was - stale but intact' ((Read-TestFile "$pathB\a.txt") -eq 'set v1' -and -not (Test-Path "$($dB.Letter)\RIT-Backup\$pc\_Previous Versions"))

    Set-TestFile "$src2\a.txt" 'set v3 - changed again' $t.AddDays(-8)
    $r = Invoke-SetRun 'set 3: drive B comes back (A is now in the drawer)' @($dB.Letter)
    Check 'set 3: drive B is brought up to date (v3)' ((Read-TestFile "$pathB\a.txt") -eq 'set v3 - changed again')
    Check "set 3: drive B's previous version is ITS OWN last backed-up version (v1), not drive A's" ((Read-TestFile "$($dB.Letter)\RIT-Backup\$pc\_Previous Versions\Docs\a.txt") -eq 'set v1')
    Check 'set 3: drive A (in the drawer) is untouched (still v2, previous v1)' ((Read-TestFile "$pathA\a.txt") -eq 'set v2 - changed' -and (Read-TestFile "$($dA.Letter)\RIT-Backup\$pc\_Previous Versions\Docs\a.txt") -eq 'set v1')
    $st = Get-Content "$userDir\status.json" -Raw | ConvertFrom-Json
    Check "set 3: status.json still remembers drive A's last result although it is not plugged in" (@($st.Drives).Count -eq 2)

    # one drive is a trap (its RIT-Backup is a junction to elsewhere): that drive is refused, the good drive is still backed up
    $dF = New-FakeDrive 'usbF'; Set-TestMarker $dF @{ BackupId = $SET; DriveId = 'drive-F' }
    $decoy2 = "$root\decoy2"; New-Item -ItemType Directory $decoy2 | Out-Null
    & cmd.exe /c mklink /J "$($dF.Dir)\RIT-Backup" $decoy2 | Out-Null
    Set-TestFile "$src2\a.txt" 'set v4 - changed' $t.AddDays(-7)
    $r = Invoke-SetRun 'set 4: drive A plus a booby-trapped drive F' @($dA.Letter, $dF.Letter)
    $resA = @($r.Results | Where-Object { $_.Drive -eq $dA.Letter })[0]; $resF = @($r.Results | Where-Object { $_.Drive -eq $dF.Letter })[0]
    Check 'set 4: the good drive was still backed up' ($resA.Ok -and (Read-TestFile "$pathA\a.txt") -eq 'set v4 - changed')
    Check 'set 4: the trapped drive was refused, reported, and nothing was written through its link' (-not $resF.Ok -and $resF.Message -like '*junction*' -and @(Get-ChildItem $decoy2 -Force -Recurse).Count -eq 0 -and -not $r.AllOk) $resF.Message
    $st = Get-Content "$userDir\status.json" -Raw | ConvertFrom-Json
    Check "set 4: status.json shows drive F as failed, drive A as OK, and still remembers drive B" (@($st.Drives).Count -eq 3 -and @($st.Drives | Where-Object { -not $_.Ok }).Count -eq 1 -and -not $st.Ok)
    Write-BackupStatus $true 'engine-level message' ''
    $st = Get-Content "$userDir\status.json" -Raw | ConvertFrom-Json
    Check 'the overall status writer keeps the per-drive results' (@($st.Drives).Count -eq 3)
    & cmd.exe /c rmdir "$($dF.Dir)\RIT-Backup" | Out-Null

    # =========================================================================
    Section '7b. Skipped folders and the whole-profile backup'
    # =========================================================================
    foreach ($case in @(@('C:\Users\Sam', $true), @('C:\Users\Sam\', $true), @('D:\Users\Dan Cohen', $true), @('C:\Users\Sam\Documents', $false),
                        @('C:\Users', $false), @('C:\Other\Users\Sam', $false), @('\\server\Users\Sam', $false), @('C:\Users\Sam\AppData\Local', $false))) {
        Check "Test-IsProfileRoot '$($case[0])' = $($case[1])" ((Test-IsProfileRoot $case[0]) -eq $case[1])
    }
    foreach ($ok in 'Videos', 'My Music', 'OneDrive - Test', $he) { Check "skip-folder name accepted: '$ok'" (Test-SkipFolderName $ok) }
    foreach ($bad in '', '..', '.', 'a\b', 'a/b', 'C:', 'Vid*', 'Vid?', 'a|b', 'a"b', 'x.', ' x', 'x ', "a`tb") { Check "skip-folder name refused: '$bad'" (-not (Test-SkipFolderName $bad)) }

    $pcd = New-FakeDrive 'pcdrive'; $prof = "$($pcd.Letter)\Users\Tester"       # a PC "drive" so the folder really looks like X:\Users\Tester
    $dG = New-FakeDrive 'usbG'; Set-TestMarker $dG @{ BackupId = $SET; DriveId = 'drive-G' }
    foreach ($f in 'Documents\doc.txt', 'Documents\AppData\keep.txt', 'Desktop\desk.txt', 'Videos\big.mp4', 'Music\song.mp3', 'AppData\Local\junk.dat',
                   'AppData\Roaming\x\cache.bin', 'NTUSER.DAT', 'ntuser.dat.LOG1', 'root.txt', 'OneDrive - Test\o.txt') {
        Set-TestFile "$prof\$f" "content of $f" $t.AddDays(-5)
    }
    $gDest = "$($dG.Letter)\RIT-Backup\$pc\Tester"
    function Invoke-ProfileRun([string]$Label, [string[]]$Skip) {
        $b1 = Get-TreeSnapshot $pcd.Dir; $o1 = Get-TreeSnapshot $outside
        $r = Invoke-BackupSet -SourcePath $prof -BackupId $SET -ComputerName $pc -Version 'test' -Candidates @($dG.Letter) -SystemDrive 'C:' -ExcludeFolders $Skip
        Check "[$Label] the profile on the PC is unchanged" ($b1 -eq (Get-TreeSnapshot $pcd.Dir))
        Check "[$Label] folder outside unchanged" ($o1 -eq (Get-TreeSnapshot $outside))
        return $r
    }
    $r = Invoke-ProfileRun 'profile 1: skip Videos + Music' @('Videos', 'Music')
    Check 'profile 1: found the drive and the backup is OK' ($r.Found -eq 1 -and $r.AllOk) (@($r.Results)[0].Message)
    Check 'profile 1: the person''s folders and files are backed up' ((Read-TestFile "$gDest\Documents\doc.txt") -eq 'content of Documents\doc.txt' -and (Read-TestFile "$gDest\Desktop\desk.txt") -eq 'content of Desktop\desk.txt' -and (Read-TestFile "$gDest\root.txt") -eq 'content of root.txt')
    Check 'profile 1: a folder called OneDrive is NOT skipped automatically (its files may be the real Documents)' ((Read-TestFile "$gDest\OneDrive - Test\o.txt") -eq 'content of OneDrive - Test\o.txt')
    Check 'profile 1: the top-level AppData is not copied at all (not even an empty folder)' (-not (Test-Path "$gDest\AppData") -and -not (Test-Path "$gDest\AppData\Local\junk.dat"))
    Check 'profile 1: only the TOP-LEVEL AppData is skipped (a folder named AppData inside Documents is a person''s data)' ((Read-TestFile "$gDest\Documents\AppData\keep.txt") -eq 'content of Documents\AppData\keep.txt')
    Check 'profile 1: NTUSER.DAT and its log files are not copied' (-not (Test-Path "$gDest\NTUSER.DAT") -and -not (Test-Path "$gDest\ntuser.dat.LOG1"))
    Check 'profile 1: the chosen folders (Videos, Music) are not copied' (-not (Test-Path "$gDest\Videos") -and -not (Test-Path "$gDest\Music"))

    # the person un-ticks Videos: it is picked up, the rest stays skipped
    $r = Invoke-ProfileRun 'profile 2: only Music skipped now' @('Music')
    Check 'profile 2: Videos is now backed up, Music and AppData still are not' ((Read-TestFile "$gDest\Videos\big.mp4") -eq 'content of Videos\big.mp4' -and -not (Test-Path "$gDest\Music") -and -not (Test-Path "$gDest\AppData"))

    # a folder skipped LATER keeps its old backup: frozen, never deleted, and its changes are no longer copied or versioned
    Set-TestFile "$prof\Documents\doc.txt" 'doc v2' $t.AddDays(-4)
    Set-TestFile "$prof\Desktop\desk.txt" 'desk v2' $t.AddDays(-4)
    $r = Invoke-ProfileRun 'profile 3: Documents skipped after it was already backed up' @('Music', 'Documents')
    Check 'profile 3: the skipped folder keeps its old backup untouched (not deleted, not updated)' ((Read-TestFile "$gDest\Documents\doc.txt") -eq 'content of Documents\doc.txt' -and (Read-TestFile "$gDest\Documents\AppData\keep.txt") -eq 'content of Documents\AppData\keep.txt')
    Check 'profile 3: no previous version was made for a skipped folder' (-not (Test-Path "$($dG.Letter)\RIT-Backup\$pc\_Previous Versions\Tester\Documents"))
    Check 'profile 3: a folder that is still included was updated, with its previous version kept' ((Read-TestFile "$gDest\Desktop\desk.txt") -eq 'desk v2' -and (Read-TestFile "$($dG.Letter)\RIT-Backup\$pc\_Previous Versions\Tester\Desktop\desk.txt") -eq 'content of Desktop\desk.txt')
    $r = Invoke-ProfileRun 'profile 4: nothing skipped' @()
    Check 'profile 4: with nothing skipped Documents is brought up to date again' ((Read-TestFile "$gDest\Documents\doc.txt") -eq 'doc v2' -and (Read-TestFile "$($dG.Letter)\RIT-Backup\$pc\_Previous Versions\Tester\Documents\doc.txt") -eq 'content of Documents\doc.txt')
    Check 'profile 4: AppData and NTUSER.DAT are STILL not copied (the fixed skips never go away)' (-not (Test-Path "$gDest\AppData") -and -not (Test-Path "$gDest\NTUSER.DAT"))

    # a folder that is not a profile root has no automatic skips (a folder named AppData in "My Documents" is just a folder)
    Set-TestFile "$srcDir\AppData\x.txt" 'plain folder' $t.AddDays(-3); Set-TestFile "$srcDir\NTUSER.DAT" 'plain file' $t.AddDays(-3); Set-TestFile "$srcDir\vid\v.txt" 'v' $t.AddDays(-3)
    $r = Invoke-Run 'non-profile folder with AppData/NTUSER.DAT names and a skipped subfolder'
    Check 'non-profile folder: AppData and NTUSER.DAT names are copied like anything else' ((Read-TestFile "$dest\AppData\x.txt") -eq 'plain folder' -and (Read-TestFile "$dest\NTUSER.DAT") -eq 'plain file')
    $b1 = Get-TreeSnapshot $pcDir
    $r = Invoke-SafeBackup -SourcePath $srcDir -DriveRoot $letter -ComputerName $pc -SystemDrive 'C:' -Version 'test' -ExcludeFolders @('vid')
    Check 'a skipped subfolder works for any chosen folder, and the PC is unchanged' ($r.Ok -and $b1 -eq (Get-TreeSnapshot $pcDir))

    # an older config.json has no skip list at all: the engine receives one empty entry and must treat it as "skip nothing"
    $r = Invoke-SafeBackup -SourcePath $srcDir -DriveRoot $letter -ComputerName $pc -SystemDrive 'C:' -ExcludeFolders @($null)
    Check 'a config with no skip list (one empty entry) backs up normally' ($r.Ok) $r.Message

    # a bad skip entry fails closed: nothing is written to the drive
    $gBefore = Get-TreeSnapshot $dG.Dir
    foreach ($badName in '..\..\Windows', 'Documents\Sub', 'C:\Windows', 'Vid*', '..', 'a|b') {
        $r = Invoke-SafeBackup -SourcePath $prof -DriveRoot $dG.Letter -ComputerName $pc -SystemDrive 'C:' -ExcludeFolders @($badName)
        Check "bad skip entry '$badName' is refused with a SAFETY message" (-not $r.Ok -and $r.Message -like 'SAFETY*') $r.Message
    }
    Check 'refused skip entries wrote nothing to the drive' ($gBefore -eq (Get-TreeSnapshot $dG.Dir))
    # the robocopy wrapper checks too. Positive control first, so the refusals below can only come from the exclusion check
    $script:SafeWriteRoots = @("$userDir\", "$($dG.Letter)\RIT-Backup\")
    Check 'positive control: a valid skipped folder is accepted by Invoke-SafeRobocopy' (-not (Throws { Invoke-SafeRobocopy -Source $prof -Dest "$($dG.Letter)\RIT-Backup\ctl" -LogFile "$userDir\pending-list.txt" -ExcludeDirs "$prof\Videos" -ListOnly }))
    foreach ($badDir in 'C:\Windows', $prof, "$prof\", "$prof\..\x", "$prof\Vid*", "$prof\a:b", "${prof}X\Videos") {
        Check "Invoke-SafeRobocopy refuses skipped folder '$badDir'" (Throws { Invoke-SafeRobocopy -Source $prof -Dest "$($dG.Letter)\RIT-Backup\ctl" -LogFile "$userDir\pending-list.txt" -ExcludeDirs $badDir -ListOnly })
    }
    foreach ($badFile in 'a\b.txt', 'C:x', '"q"', '') {
        Check "Invoke-SafeRobocopy refuses file pattern '$badFile'" (Throws { Invoke-SafeRobocopy -Source $prof -Dest "$($dG.Letter)\RIT-Backup\ctl" -LogFile "$userDir\pending-list.txt" -ExcludeFiles $badFile -ListOnly })
    }
    Check 'positive control: the largest allowed retry settings are accepted by Invoke-SafeRobocopy' (-not (Throws { Invoke-SafeRobocopy -Source $prof -Dest "$($dG.Letter)\RIT-Backup\ctl" -LogFile "$userDir\pending-list.txt" -RetryCount 10 -RetryWaitSeconds 30 -ListOnly }))
    foreach ($badRetry in @(@('RetryCount', 11), @('RetryCount', -1), @('RetryCount', 1000), @('RetryWaitSeconds', 31), @('RetryWaitSeconds', -1))) {
        $retryArg = @{}; $retryArg[$badRetry[0]] = $badRetry[1]
        Check "Invoke-SafeRobocopy refuses -$($badRetry[0]) $($badRetry[1])" (Throws { Invoke-SafeRobocopy -Source $prof -Dest "$($dG.Letter)\RIT-Backup\ctl" -LogFile "$userDir\pending-list.txt" @retryArg -ListOnly })
    }
    Check 'the profile was never changed by those attempts' ((Read-TestFile "$prof\Documents\doc.txt") -eq 'doc v2' -and (Test-Path "$prof\NTUSER.DAT") -and (Test-Path "$prof\AppData\Local\junk.dat"))

    # =========================================================================
    Section '7c. "Backup finished / failed" notifications: when to tell the person, and what to say'
    # =========================================================================
    function New-Res([string]$Drive, [string]$Id, [bool]$Ok, $Code) { [pscustomobject]@{ Drive = $Drive; DriveId = $Id; Ok = $Ok; RobocopyCode = $Code } }
    $T0 = [datetime]::new(2026, 11, 19, 12, 0, 0, [DateTimeKind]::Utc)
    $p = Get-ToastPlan -Results @(New-Res 'E:' 'A' $true 1) -Previous $null -NowUtc $T0
    Check 'notify: new files were copied -> "finished" for that drive' ($p.Kind -eq 'finished' -and ($p.Drives -join ',') -eq 'E:')
    foreach ($code in 0, 2) {
        $p = Get-ToastPlan -Results @(New-Res 'E:' 'A' $true $code) -Previous $null -NowUtc $T0
        Check "notify: robocopy exit $code (nothing new copied) is silent" ($p.Kind -eq 'none')
    }
    foreach ($code in 3, 5, 7) {
        $p = Get-ToastPlan -Results @(New-Res 'E:' 'A' $true $code) -Previous $null -NowUtc $T0
        Check "notify: robocopy exit $code (files copied, plus extras/mismatches) counts as finished" ($p.Kind -eq 'finished')
    }
    # failure: tell once, repeat only after 24 hours; state survives a JSON round-trip (that is how it is really stored)
    $p1 = Get-ToastPlan -Results @(New-Res 'E:' 'A' $false 8) -Previous $null -NowUtc $T0
    Check 'notify: a failed drive -> "failed", naming the drive' ($p1.Kind -eq 'failed' -and ($p1.Drives -join ',') -eq 'E:')
    $s1 = ($p1.State | ConvertTo-Json -Depth 6 | ConvertFrom-Json)
    $p2 = Get-ToastPlan -Results @(New-Res 'E:' 'A' $false 8) -Previous $s1 -NowUtc $T0.AddHours(8)
    Check 'notify: the same failure 8 hours later is silent (no nagging three times a day)' ($p2.Kind -eq 'none')
    $s2 = ($p2.State | ConvertTo-Json -Depth 6 | ConvertFrom-Json)
    $p3 = Get-ToastPlan -Results @(New-Res 'E:' 'A' $false 8) -Previous $s2 -NowUtc $T0.AddHours(25)
    Check 'notify: still failing 25 hours after the LAST popup -> reminded again (the silent run did not reset the clock)' ($p3.Kind -eq 'failed')
    $p4 = Get-ToastPlan -Results @(New-Res 'E:' 'A' $true 0) -Previous ($p3.State | ConvertTo-Json -Depth 6 | ConvertFrom-Json) -NowUtc $T0.AddHours(26)
    Check 'notify: works again after a failure -> "recovered", even though nothing new was copied' ($p4.Kind -eq 'recovered')
    $p5 = Get-ToastPlan -Results @(New-Res 'E:' 'A' $true 0) -Previous ($p4.State | ConvertTo-Json -Depth 6 | ConvertFrom-Json) -NowUtc $T0.AddHours(27)
    Check 'notify: ...and the next quiet run is silent again' ($p5.Kind -eq 'none')
    # two drives: one drive's problem is never mistaken for another drive's recovery
    $pa = Get-ToastPlan -Results @(New-Res 'E:' 'A' $true 1; New-Res 'F:' 'B' $false 8) -Previous $null -NowUtc $T0
    Check 'notify: one drive OK and one failed -> "failed", naming ONLY the failed drive' ($pa.Kind -eq 'failed' -and ($pa.Drives -join ',') -eq 'F:')
    $pb = Get-ToastPlan -Results @(New-Res 'E:' 'A' $true 0) -Previous ($pa.State | ConvertTo-Json -Depth 6 | ConvertFrom-Json) -NowUtc $T0.AddHours(1)
    Check 'notify: drive F is unplugged and drive E runs fine -> NOT "working again" (F was never fixed)' ($pb.Kind -eq 'none')
    $pc2 = Get-ToastPlan -Results @(New-Res 'G:' 'B' $true 1) -Previous ($pb.State | ConvertTo-Json -Depth 6 | ConvertFrom-Json) -NowUtc $T0.AddHours(2)
    Check 'notify: drive F comes back under another letter (same DriveId) and works -> "recovered"' ($pc2.Kind -eq 'recovered' -and ($pc2.Drives -join ',') -eq 'G:')
    # an engine-level failure (e.g. a safety refusal / crash) has no drive
    $pe = Get-ToastPlan -Results @(New-Res '' 'engine' $false $null) -Previous $null -NowUtc $T0
    Check 'notify: an engine-level failure -> "failed" with no drive named' ($pe.Kind -eq 'failed' -and $pe.Drives.Count -eq 0)
    $pf = Get-ToastPlan -Results @(New-Res 'E:' 'A' $true 0) -Previous ($pe.State | ConvertTo-Json -Depth 6 | ConvertFrom-Json) -NowUtc $T0.AddHours(1)
    Check 'notify: a normal run after an engine-level failure -> "recovered"' ($pf.Kind -eq 'recovered')
    Check 'notify: a failure beats a recovery in the same run (the bad news is never hidden)' ((Get-ToastPlan -Results @(New-Res 'E:' 'A' $true 0; New-Res 'F:' 'B' $false 8) -Previous ($pa.State | ConvertTo-Json -Depth 6 | ConvertFrom-Json) -NowUtc $T0.AddDays(2)).Kind -eq 'failed')
    # the words
    $strAll = Get-Content (Join-Path $filesDir 'strings.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($lang in 'en', 'he') {
        foreach ($k in 'failed', 'recovered', 'finished') {
            $x = Get-ToastText -Plan ([pscustomobject]@{ Kind = $k; Drives = @('E:', 'F:') }) -S $strAll.$lang -Lrm ([string][char]0x200E)
            Check "notify text [$lang/$k]: has a title and a message naming both drives, nothing left unfilled" ($x.Title -and $x.Body -and $x.Body -like '*E:*' -and $x.Body -like '*F:*' -and $x.Body -notmatch '\{\d\}')
        }
        $x = Get-ToastText -Plan ([pscustomobject]@{ Kind = 'failed'; Drives = @() }) -S $strAll.$lang
        Check "notify text [$lang]: a failure with no drive says 'this computer' and points at the icon" ($x.Body -like "*$($strAll.$lang.toastThisPc)*" -and $x.Body -like "*$($strAll.$lang.shortcutName)*")
    }
    Check 'notify text: no popup for "none"' ($null -eq (Get-ToastText -Plan ([pscustomobject]@{ Kind = 'none'; Drives = @() }) -S $strAll.en))
    # the memory file: only ever written in the per-user folder; corrupt = start fresh
    Save-NotifyState $p3.State
    $back = Read-NotifyState
    Check 'notify: the memory file round-trips' ($back.Drives.'id:A'.Status -eq 'failed')
    Check 'notify: ...and is written in the per-user folder only' (Test-Path "$userDir\notify.json")
    [IO.File]::WriteAllText("$userDir\notify.json", '{ not json')
    Check 'notify: a corrupt memory file is treated as "no memory" (never an error)' ($null -eq (Read-NotifyState))
    Remove-Item "$userDir\notify.json" -Force

    # =========================================================================
    Section '7d. The real engine (Backup-ToUsb.ps1) end to end: exit codes, the lock, no popup in the way'
    # =========================================================================
    # The engine runs as a child process with its OWN per-user folder (LOCALAPPDATA redirected to a temp folder), so this never
    # touches the real log/status of whoever runs the test. -NoToast: no popup appears during the test.
    $engLocal = "$root\engine-localappdata"; New-Item -ItemType Directory $engLocal -Force | Out-Null
    $engSet = [guid]::NewGuid().ToString()
    $dX = New-FakeDrive 'usbX'; Set-TestMarker $dX @{ BackupId = $engSet; DriveId = 'drive-X' }
    $engSrc = "$root\engine pc\Docs"; Set-TestFile "$engSrc\e.txt" 'engine v1' $t.AddDays(-2)
    $engCfg = "$root\engine-config.json"
    ([ordered]@{ SourcePath = $engSrc; BackupId = $engSet; ComputerName = 'ENGPC'; ExcludeFolders = @() } | ConvertTo-Json) | Set-Content $engCfg -Encoding UTF8
    function Invoke-Engine([string]$Cfg, [switch]$Toast) {
        $old = $env:LOCALAPPDATA; $env:LOCALAPPDATA = $engLocal
        try {
            $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $enginePath, '-ConfigPath', $Cfg, '-SettleSeconds', '0')
            if (-not $Toast) { $a += '-NoToast' }
            & powershell.exe @a | Out-Null
            return [int]$LASTEXITCODE
        } finally { $env:LOCALAPPDATA = $old }
    }
    $pcBefore = Get-TreeSnapshot "$root\engine pc"
    $code = Invoke-Engine $engCfg
    Check 'engine: a normal run exits 0 and backs the folder up' ($code -eq 0 -and (Read-TestFile "$($dX.Letter)\RIT-Backup\ENGPC\Docs\e.txt") -eq 'engine v1') "exit=$code"
    Check 'engine: the PC folder is unchanged' ($pcBefore -eq (Get-TreeSnapshot "$root\engine pc"))
    $engUser = "$engLocal\RIT-UsbBackup"
    Check 'engine: status.json says OK and the popup memory was written (finished)' ((Get-Content "$engUser\status.json" -Raw | ConvertFrom-Json).Ok -eq $true -and (Test-Path "$engUser\notify.json"))
    $probe = New-Object System.Threading.Mutex($false, 'Global\RIT-UsbBackup-Run')
    $free = $probe.WaitOne(0); if ($free) { $probe.ReleaseMutex() }
    Check 'engine: the lock is released when the engine ends (nothing left blocking the next run)' $free
    # another run holds the lock: the engine must step aside (exit 2) and write nothing
    $held = $probe.WaitOne(0)
    $before = if (Test-Path "$engUser\status.json") { (Get-Item "$engUser\status.json").LastWriteTimeUtc.Ticks } else { 0 }
    $code = Invoke-Engine $engCfg
    $after = if (Test-Path "$engUser\status.json") { (Get-Item "$engUser\status.json").LastWriteTimeUtc.Ticks } else { 0 }
    if ($held) { $probe.ReleaseMutex() }; $probe.Dispose()
    Check 'engine: while another backup holds the lock it exits 2 and changes nothing' ($held -and $code -eq 2 -and $before -eq $after) "held=$held exit=$code"
    $code = Invoke-Engine "$root\no-such-config.json"
    Check 'engine: a missing config exits 1 (and releases the lock)' ($code -eq 1)
    # failure: this drive's RIT-Backup is a junction -> refused; the engine exits 1 and still ends cleanly
    $trap = "$root\engine-trap"; New-Item -ItemType Directory $trap -Force | Out-Null
    $dY = New-FakeDrive 'usbY'; Set-TestMarker $dY @{ BackupId = $engSet; DriveId = 'drive-Y' }
    & cmd.exe /c mklink /J "$($dY.Dir)\RIT-Backup" $trap | Out-Null
    Set-TestFile "$engSrc\e.txt" 'engine v2' $t.AddDays(-1)
    $code = Invoke-Engine $engCfg
    Check 'engine: one refused drive makes the run exit 1, while the good drive is still backed up' ($code -eq 1 -and (Read-TestFile "$($dX.Letter)\RIT-Backup\ENGPC\Docs\e.txt") -eq 'engine v2') "exit=$code"
    Check 'engine: nothing was written through the booby-trapped drive link' (@(Get-ChildItem $trap -Force -Recurse).Count -eq 0)
    $nst = Get-Content "$engUser\notify.json" -Raw | ConvertFrom-Json
    Check 'engine: the failure was remembered per drive for the popup rules (drive Y failed, drive X ok)' ($nst.Drives.'id:drive-Y'.Status -eq 'failed' -and $nst.Drives.'id:drive-X'.Status -eq 'ok')
    & cmd.exe /c rmdir "$($dY.Dir)\RIT-Backup" | Out-Null
    # nothing plugged in for this set: quiet exit 0, no popup memory change
    $emptyCfg = "$root\engine-empty.json"
    ([ordered]@{ SourcePath = $engSrc; BackupId = [guid]::NewGuid().ToString(); ComputerName = 'ENGPC'; ExcludeFolders = @() } | ConvertTo-Json) | Set-Content $emptyCfg -Encoding UTF8
    $nBefore = Get-Content "$engUser\notify.json" -Raw
    $code = Invoke-Engine $emptyCfg
    Check 'engine: no drive of the set plugged in -> exit 0, nothing changed' ($code -eq 0 -and (Get-Content "$engUser\notify.json" -Raw) -eq $nBefore)
    # an engine-level crash (bad config) is reported as a failure, never a hang
    '{ not json' | Set-Content "$root\engine-bad.json" -Encoding UTF8
    $code = Invoke-Engine "$root\engine-bad.json"
    Check 'engine: a corrupt config exits 1' ($code -eq 1)
    # the popup runs AFTER the lock is released: in the source, the lock release comes before the popup call
    $engText = Get-Content $enginePath -Raw
    Check 'engine: the lock is released BEFORE any popup is shown (order in the source)' ($engText.IndexOf('ReleaseMutex()') -ge 0 -and $engText.IndexOf('ReleaseMutex()') -lt $engText.LastIndexOf('Send-BackupNotification'))
    Check 'engine: the popup is never called inside the locked block' (([regex]::Matches($engText, 'Send-BackupNotification')).Count -eq 2 -and $engText.LastIndexOf('Send-BackupNotification') -gt $engText.IndexOf('finally'))

    # =========================================================================
    Section '7d. Any folder as the backup place, named folders, file filters, online-only files'
    # =========================================================================
    foreach ($case in @(
            @('E:', $true), @('E:\', $true), @('E:\Customer Backups', $true), @('E:\a\b c\d', $true), @('\\fileserver\Public\Backups', $true),
            @('\\192.0.2.5\Public', $true), @('//fileserver/Public/x', $true),
            @('C:', $false), @('C:\', $false), @('C:\Backups', $false), @('c:\x', $false),
            @('E', $false), @('', $false), @('E:\..\x', $false), @('E:\a\..\b', $false), @('E:\.\x', $false), @('E:\a*', $false),
            @('E:\a?', $false), @('E:\a|b', $false), @('E:\x:stream', $false), @('E:\trailingdot.', $false), @('relative\x', $false),
            @('\\fileserver', $false), @('\\fileserver\', $false), @('\\localhost\C$\x', $false), @('\\127.0.0.1\Public', $false),
            @('\\TESTHOST\share', $false), @('\\testhost.local\share', $false), @('\\.\E:\x', $false), @('\\?\E:\x', $false))) {
        $ok = -not (Throws { [void](Get-BackupBase $case[0] -SystemDrive 'C:' -ThisComputer 'TESTHOST') })
        Check "backup place '$($case[0])' accepted = $($case[1])" ($ok -eq $case[1])
    }

    $script:SafeWriteRoots = @("$userDir\", '\\fileserver\Public\Backups\RIT-Backup\')
    Check 'guard allows a file inside a network backup area' (-not (Throws { Assert-SafeWritePath '\\fileserver\Public\Backups\RIT-Backup\PC1\x.txt' }))
    foreach ($p in '\\fileserver\Public\Backups\x.txt', '\\fileserver\Public\Backups\RIT-Backup\..\x.txt', '\\fileserver\Public\Backups\RIT-BackupX\x.txt', '\\fileserver\Public',
        '\\other\Public\Backups\RIT-Backup\x.txt', '\\fileserver\Public\Backups\RIT-Backup\x.txt:stream') {
        Check "guard refuses on a network backup area: '$p'" (Throws { Assert-SafeWritePath $p })
    }
    $script:SafeWriteRoots = @("$userDir\")

    $dBase = New-FakeDrive 'usbBase'
    $baseDir = "$($dBase.Letter)\Customer Backups"
    $pcA = "$root\pcA"; $pcB = "$root\pcB"
    $old = (Get-Date).AddDays(-3)
    Set-TestFile "$pcA\Documents\a.txt" 'A doc v1' $old
    Set-TestFile "$pcB\Documents\b.txt" 'B doc v1' $old
    function Invoke-FolderRun([string]$Label, [string]$Src, [hashtable]$Extra = @{}, [string]$Base = $baseDir) {
        $s1 = Get-TreeSnapshot $Src
        $r = Invoke-SafeBackup -SourcePath $Src -DriveRoot $Base -ComputerName $pc -SystemDrive 'C:' -Version 'test' @Extra
        Check "[$Label] the PC folder was not changed" ($s1 -eq (Get-TreeSnapshot $Src))
        return $r
    }
    $pcRootB = "$baseDir\RIT-Backup\$pc"

    $r = Invoke-FolderRun 'missing base folder' "$pcA\Documents"
    Check 'a backup folder that does not exist is refused and not created' (-not $r.Ok -and $r.Message -like '*not found*' -and -not (Test-Path $baseDir)) $r.Message
    [void](New-Item -ItemType Directory $baseDir)

    $r = Invoke-SafeBackup -SourcePath "$pcA\Documents" -DriveRoot $baseDir -ComputerName $pc -SystemDrive $dBase.Letter
    Check 'a folder on the system drive is refused' (-not $r.Ok -and $r.Message -like '*on the system drive*' -and -not (Test-Path "$baseDir\RIT-Backup")) $r.Message
    $r = Invoke-SafeBackup -SourcePath "$pcA\Documents" -DriveRoot '\\localhost\C$\Backups' -ComputerName $pc -SystemDrive 'C:'
    Check 'a network path that points back at this PC is refused' (-not $r.Ok -and $r.Message -like '*this PC itself*') $r.Message
    $r = Invoke-SafeBackup -SourcePath "$baseDir\Inside" -DriveRoot $baseDir -ComputerName $pc -SystemDrive 'C:'
    Check 'a folder to back up that is inside the backup folder is refused' (-not $r.Ok -and $r.Message -like 'SAFETY*') $r.Message

    $r1 = Invoke-FolderRun 'Alice documents' "$pcA\Documents" @{ DestName = 'Alice - Documents' }
    $r2 = Invoke-FolderRun 'Bob documents' "$pcB\Documents" @{ DestName = 'Bob - Documents' }
    Check 'two folders both called Documents are backed up side by side' ($r1.Ok -and $r2.Ok -and (Read-TestFile "$pcRootB\Alice - Documents\a.txt") -eq 'A doc v1' -and (Read-TestFile "$pcRootB\Bob - Documents\b.txt") -eq 'B doc v1') "$($r1.Message) $($r2.Message)"
    Check 'neither backup holds the other one''s file' (-not (Test-Path "$pcRootB\Alice - Documents\b.txt") -and -not (Test-Path "$pcRootB\Bob - Documents\a.txt"))
    Check 'each named folder has its own state file, and there is no shared one' ((Test-Path "$pcRootB\_state-Alice - Documents.json") -and (Test-Path "$pcRootB\_state-Bob - Documents.json") -and -not (Test-Path "$pcRootB\_state.json"))

    $bobState = (Get-FileHash -LiteralPath "$pcRootB\_state-Bob - Documents.json" -Algorithm SHA256).Hash
    [IO.File]::WriteAllText("$pcRootB\_state-Alice - Documents.json", '{"Status":"running","DirtySinceUtc":"2026-01-01T00:00:00.0000000Z"}')
    Set-TestFile "$pcA\Documents\a.txt" 'A doc v2' (Get-Date).AddDays(-2)
    Set-TestFile "$pcA\Documents\a2.txt" 'A new file' (Get-Date).AddDays(-2)
    $r = Invoke-FolderRun 'Alice again' "$pcA\Documents" @{ DestName = 'Alice - Documents' }
    $aliceState = Get-Content "$pcRootB\_state-Alice - Documents.json" -Raw | ConvertFrom-Json
    Check 'a second run after an unfinished one continues: new and changed files arrive' ($r.Ok -and (Read-TestFile "$pcRootB\Alice - Documents\a.txt") -eq 'A doc v2' -and (Read-TestFile "$pcRootB\Alice - Documents\a2.txt") -eq 'A new file') $r.Message
    Check 'the unfinished run is marked done afterwards, and the other folder''s state was not touched' ($aliceState.Status -eq 'done' -and (Get-FileHash -LiteralPath "$pcRootB\_state-Bob - Documents.json" -Algorithm SHA256).Hash -eq $bobState)

    foreach ($bad in '..\x', 'a\b', 'a/b', '_Previous Versions', 'x.', ' x', 'C:', 'a*') {
        $r = Invoke-SafeBackup -SourcePath "$pcA\Documents" -DriveRoot $baseDir -ComputerName $pc -SystemDrive 'C:' -DestName $bad
        Check "backup folder name refused: '$bad'" (-not $r.Ok -and $r.Message -like 'SAFETY*') $r.Message
    }
    Check 'the refused names created nothing' (@(Get-ChildItem $pcRootB -Directory -Force | Where-Object { $_.Name -notin 'Alice - Documents', 'Bob - Documents', '_Previous Versions' }).Count -eq 0)

    Set-TestFile "$pcA\Outlook\mail.pst" 'PST data' $old
    Set-TestFile "$pcA\Outlook\mail.ost" 'OST data' $old
    Set-TestFile "$pcA\Outlook\sub\deep.pst" 'deep PST' $old
    Set-TestFile "$pcA\Outlook\sub\other.txt" 'other' $old
    [void][IO.Directory]::CreateDirectory("$pcA\Outlook\empty folder")
    $r = Invoke-FolderRun 'only PST files' "$pcA\Outlook" @{ DestName = 'Alice - Outlook files'; IncludeFiles = @('*.pst') }
    Check 'only the named kind of file is copied' ($r.Ok -and (Read-TestFile "$pcRootB\Alice - Outlook files\mail.pst") -eq 'PST data' -and (Read-TestFile "$pcRootB\Alice - Outlook files\sub\deep.pst") -eq 'deep PST' -and -not (Test-Path "$pcRootB\Alice - Outlook files\mail.ost") -and -not (Test-Path "$pcRootB\Alice - Outlook files\sub\other.txt")) $r.Message
    Check 'no empty folders are created when only some files are wanted' (-not (Test-Path "$pcRootB\Alice - Outlook files\empty folder"))
    $r = Invoke-FolderRun 'skip OST files' "$pcA\Outlook" @{ DestName = 'Alice - No OST'; ExcludeFiles = @('*.ost') }
    Check 'a skipped file pattern is left out and everything else is copied' ($r.Ok -and (Test-Path "$pcRootB\Alice - No OST\mail.pst") -and (Test-Path "$pcRootB\Alice - No OST\sub\other.txt") -and -not (Test-Path "$pcRootB\Alice - No OST\mail.ost"))
    foreach ($case in @(@('IncludeFiles', '..\x'), @('IncludeFiles', 'a\b'), @('IncludeFiles', '/MIR'), @('IncludeFiles', '-x'), @('IncludeFiles', ''), @('IncludeFiles', 'a:b'),
            @('ExcludeFiles', 'a\b'), @('ExcludeFiles', ''), @('ExcludeFiles', 'a|b'))) {
        $filter = @{}; $filter[$case[0]] = @($case[1])
        $r = Invoke-SafeBackup -SourcePath "$pcA\Outlook" -DriveRoot $baseDir -ComputerName $pc -SystemDrive 'C:' -DestName 'Alice - Bad filter' @filter
        Check "file pattern refused: $($case[0]) '$($case[1])'" (-not $r.Ok -and $r.Message -like 'SAFETY*') $r.Message
    }
    Check 'refused file patterns wrote nothing' (-not (Test-Path "$pcRootB\Alice - Bad filter") -and -not (Test-Path "$pcRootB\_state-Alice - Bad filter.json"))

    Set-TestFile "$pcA\Cloud\local.txt" 'on the disk' $old
    Set-TestFile "$pcA\Cloud\online-only.txt" 'placeholder' $old
    [IO.File]::SetAttributes("$pcA\Cloud\online-only.txt", [IO.FileAttributes]::Offline)
    $r = Invoke-FolderRun 'online-only skipped' "$pcA\Cloud" @{ DestName = 'Alice - Cloud skipped'; SkipCloudOnly = $true }
    Check 'online-only files are skipped when asked, the others are copied' ($r.Ok -and (Test-Path "$pcRootB\Alice - Cloud skipped\local.txt") -and -not (Test-Path "$pcRootB\Alice - Cloud skipped\online-only.txt")) $r.Message
    $r = Invoke-FolderRun 'online-only copied' "$pcA\Cloud" @{ DestName = 'Alice - Cloud all' }
    Check 'without the option the behaviour is exactly as before (every file is copied)' ($r.Ok -and (Test-Path "$pcRootB\Alice - Cloud all\local.txt") -and (Test-Path "$pcRootB\Alice - Cloud all\online-only.txt"))
    Check 'the online-only file on the PC still has its attributes' (([IO.File]::GetAttributes("$pcA\Cloud\online-only.txt") -band [IO.FileAttributes]::Offline) -ne 0)

    Set-TestFile "$pcA\Progress\small.txt" 'small file' $old
    [IO.File]::WriteAllBytes("$pcA\Progress\big.bin", (New-Object byte[] (8MB)))
    $script:ProgressSeen = New-Object System.Collections.Generic.List[string]
    $r = Invoke-FolderRun 'with file progress' "$pcA\Progress" @{ DestName = 'Alice - Progress'; OnFileProgress = { param($name, $pct) $script:ProgressSeen.Add("$name|$pct") } }
    Check 'with -OnFileProgress the same files are copied' ($r.Ok -and (Read-TestFile "$pcRootB\Alice - Progress\small.txt") -eq 'small file' -and (Get-Item -LiteralPath "$pcRootB\Alice - Progress\big.bin").Length -eq 8MB) $r.Message
    $pcts = @($script:ProgressSeen | ForEach-Object { [int]($_.Split('|')[1]) })
    Check '-OnFileProgress is told each file name with a percentage from 0 to 100' (@($script:ProgressSeen | Where-Object { $_ -like 'big.bin|*' }).Count -gt 0 -and $pcts.Count -gt 0 -and @($pcts | Where-Object { $_ -lt 0 -or $_ -gt 100 }).Count -eq 0) ($script:ProgressSeen -join ', ')
    $script:ProgressSeen.Clear()
    $r = Invoke-FolderRun 'with file progress, nothing new' "$pcA\Progress" @{ DestName = 'Alice - Progress'; OnFileProgress = { param($name, $pct) $script:ProgressSeen.Add("$name|$pct") } }
    Check 'a second run with -OnFileProgress copies nothing and reports nothing' ($r.Ok -and $script:ProgressSeen.Count -eq 0) ($script:ProgressSeen -join ', ')

    $oddName = 'b ' + [char]0x201C + 'quoted' + [char]0x201D + ' name.txt'
    Set-TestFile "$pcA\OddNames\a first.txt" 'first' $old
    Set-TestFile "$pcA\OddNames\$oddName" 'odd' $old
    Set-TestFile "$pcA\OddNames\z last.txt" 'last' $old
    $savedOut = [Console]::OutputEncoding
    try {
        # code page 437 is where curly quotes reach the progress lines as straight quotes, which are not allowed in a path
        [Console]::OutputEncoding = [Text.Encoding]::GetEncoding(437)
        $script:ProgressSeen.Clear()
        $r = Invoke-FolderRun 'odd file name with file progress' "$pcA\OddNames" @{ DestName = 'Alice - Odd names'; OnFileProgress = { param($name, $pct) $script:ProgressSeen.Add("$name|$pct") } }
        Check 'a file name the console cannot show (curly quotes) does not stop a copy that shows progress' ($r.Ok -and (Read-TestFile "$pcRootB\Alice - Odd names\$oddName") -eq 'odd' -and (Read-TestFile "$pcRootB\Alice - Odd names\z last.txt") -eq 'last') $r.Message
        Check 'progress is still reported for the files after the odd name' (@($script:ProgressSeen | Where-Object { $_ -like 'z last.txt|*' }).Count -gt 0) ($script:ProgressSeen -join ', ')
        $r = Invoke-FolderRun 'progress script block that fails' "$pcA\OddNames" @{ DestName = 'Alice - Odd names 2'; OnFileProgress = { param($name, $pct) throw 'the display failed' } }
        Check 'a progress script block that fails does not stop the copy' ($r.Ok -and (Read-TestFile "$pcRootB\Alice - Odd names 2\a first.txt") -eq 'first' -and (Read-TestFile "$pcRootB\Alice - Odd names 2\z last.txt") -eq 'last') $r.Message
    } finally { [Console]::OutputEncoding = $savedOut }

    function Get-RobocopyOptions([string]$LogPath) {
        $m = [regex]::Match([IO.File]::ReadAllText((ConvertTo-LongPath $LogPath), [Text.Encoding]::Unicode), '(?m)^\s*Options\s*:\s*(.*)$')
        if ($m.Success) { return " $($m.Groups[1].Value.Trim()) " } else { return '' }
    }
    Set-TestFile "$pcA\Retry\one.txt" 'retry one' $old
    $r = Invoke-FolderRun 'default retry settings' "$pcA\Retry" @{ DestName = 'Alice - Retry default' }
    $opt = Get-RobocopyOptions "$pcRootB\Alice - Retry default\_last-backup-log.txt"
    Check 'without the retry options robocopy is still told /R:2 /W:5, as before' ($r.Ok -and $opt -like '* /R:2 *' -and $opt -like '* /W:5 *' -and (Read-TestFile "$pcRootB\Alice - Retry default\one.txt") -eq 'retry one') "$($r.Message) [$opt]"
    $r = Invoke-FolderRun 'no retries, no waiting' "$pcA\Retry" @{ DestName = 'Alice - Retry none'; RetryCount = 0; RetryWaitSeconds = 0 }
    $opt = Get-RobocopyOptions "$pcRootB\Alice - Retry none\_last-backup-log.txt"
    Check '-RetryCount 0 -RetryWaitSeconds 0 gives /R:0 /W:0 on a real copy and the file is still copied' ($r.Ok -and $opt -like '* /R:0 *' -and $opt -like '* /W:0 *' -and $opt -notlike '* /R:2 *' -and (Read-TestFile "$pcRootB\Alice - Retry none\one.txt") -eq 'retry one') "$($r.Message) [$opt]"
    $r = Invoke-FolderRun 'other retry numbers' "$pcA\Retry" @{ DestName = 'Alice - Retry 3 1'; RetryCount = 3; RetryWaitSeconds = 1 }
    $opt = Get-RobocopyOptions "$pcRootB\Alice - Retry 3 1\_last-backup-log.txt"
    Check 'the numbers given are the numbers robocopy gets (/R:3 /W:1)' ($r.Ok -and $opt -like '* /R:3 *' -and $opt -like '* /W:1 *') "$($r.Message) [$opt]"
    $r = Invoke-FolderRun 'retry numbers with file progress' "$pcA\Retry" @{ DestName = 'Alice - Retry progress'; RetryCount = 1; RetryWaitSeconds = 2; OnFileProgress = { param($name, $pct) } }
    $opt = Get-RobocopyOptions "$pcRootB\Alice - Retry progress\_last-backup-log.txt"
    Check 'the retry numbers also reach robocopy when -OnFileProgress is used (/R:1 /W:2)' ($r.Ok -and $opt -like '* /TEE *' -and $opt -like '* /R:1 *' -and $opt -like '* /W:2 *' -and (Read-TestFile "$pcRootB\Alice - Retry progress\one.txt") -eq 'retry one') "$($r.Message) [$opt]"
    $r = Invoke-FolderRun 'largest retry numbers' "$pcA\Retry" @{ DestName = 'Alice - Retry max'; RetryCount = 10; RetryWaitSeconds = 30 }
    $opt = Get-RobocopyOptions "$pcRootB\Alice - Retry max\_last-backup-log.txt"
    Check 'the largest allowed numbers (10 retries, 30 seconds) are accepted' ($r.Ok -and $opt -like '* /R:10 *' -and $opt -like '* /W:30 *') "$($r.Message) [$opt]"
    foreach ($case in @(@('RetryCount', 11), @('RetryCount', -1), @('RetryWaitSeconds', 31), @('RetryWaitSeconds', -1))) {
        $retry = @{}; $retry[$case[0]] = $case[1]
        $r = Invoke-SafeBackup -SourcePath "$pcA\Retry" -DriveRoot $baseDir -ComputerName $pc -SystemDrive 'C:' -DestName 'Alice - Bad retry' @retry
        Check "retry setting refused: -$($case[0]) $($case[1])" (-not $r.Ok -and $r.Message -like 'SAFETY*') $r.Message
    }
    Check 'refused retry settings wrote nothing' (-not (Test-Path "$pcRootB\Alice - Bad retry") -and -not (Test-Path "$pcRootB\_state-Alice - Bad retry.json"))

    $filesOnBase = Get-AllFilePaths $dBase.Dir
    Check 'everything written to the backup folder is inside its RIT-Backup folder' ($filesOnBase.Count -gt 10 -and @($filesOnBase | Where-Object { $_ -notlike '\Customer Backups\RIT-Backup\*' }).Count -eq 0) "files=$($filesOnBase.Count)"

    # =========================================================================
    Section '8. Final audit'
    # =========================================================================
    Check 'the junction target outside the backup still has only its original file' ((@(Get-ChildItem $outside -Recurse -Force -File).Count -eq 1) -and (Read-TestFile "$outside\secret.txt") -eq 'must never be touched or copied')
    $allFiles = Get-AllFilePaths $driveDir
    Check 'every file on the fake drive is inside RIT-Backup' ($allFiles.Count -gt 20 -and @($allFiles | Where-Object { $_ -notlike '\RIT-Backup\*' }).Count -eq 0) "files=$($allFiles.Count)"
    Check 'the per-user folder holds only log/list files' (@(Get-ChildItem $userDir -Force | Where-Object { $_.Name -notin 'backup.log', 'pending-list.txt', 'status.json' }).Count -eq 0)
}
catch {
    $script:Fail++
    Write-Host "  FAIL  the test run itself crashed: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host $_.ScriptStackTrace
}
finally {
    try { & subst.exe $letter /D | Out-Null } catch { }
    foreach ($x in $script:ExtraDrives) { try { & subst.exe $x /D | Out-Null } catch { } }
    try { & cmd.exe /c rmdir "$srcDir\junction" 2>$null | Out-Null } catch { }
    try { & cmd.exe /c rmdir "$root\usbF\RIT-Backup" 2>$null | Out-Null } catch { }
    try { Remove-Item -LiteralPath (ConvertTo-LongPath $root) -Recurse -Force -ErrorAction SilentlyContinue } catch { }
}

Write-Host ''
$color = if ($script:Fail -eq 0) { 'Green' } else { 'Red' }
Write-Host ("RESULT: {0} passed, {1} failed" -f $script:Pass, $script:Fail) -ForegroundColor $color
exit ([int]($script:Fail -gt 0))
