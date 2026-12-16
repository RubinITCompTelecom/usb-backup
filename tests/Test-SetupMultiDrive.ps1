<#
.SYNOPSIS
    Tests the SETUP step's multi-drive logic (Invoke-Setup + Merge-MarkerIds in Install-UsbBackup.ps1):
    adding a second drive to the same backup set, joining a drive that already belongs to another PC's
    set, upgrading an older single-drive install, and refusing unsafe choices without writing anything.

.DESCRIPTION
    Invoke-Setup normally needs administrator rights (event log + Scheduled Task). This test loads the
    function from the installer and patches out ONLY those two admin-only lines, so the marker/config
    logic can run as a normal user against fake drives (temporary subst drive letters) in %TEMP%.
    It registers its own throwaway task name and removes it; the real "RIT USB Backup" task and the real
    C:\ProgramData\RIT-UsbBackup folder are never touched.

    Usage:  powershell -NoProfile -ExecutionPolicy Bypass -File Test-SetupMultiDrive.ps1
    Exit code 0 = all passed, 1 = something failed.
#>
$ErrorActionPreference = 'Stop'
$Root = Join-Path (Split-Path -Parent $PSScriptRoot) 'USB Backup Setup\files'      # where Invoke-Setup copies the program files FROM
$work = Join-Path ([IO.Path]::GetTempPath()) ('rit-setup-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory $work | Out-Null
$InstallDir = Join-Path $work 'installed'; $TaskName = 'RIT-test-setup-merge'; $DailyAt = '00:30,12:30,18:30'
$PackageVersion = 'test'; $InstalledEngine = Join-Path $InstallDir 'Backup-ToUsb.ps1'

$tk = $null; $er = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $Root 'Install-UsbBackup.ps1'), [ref]$tk, [ref]$er)
. (Join-Path $Root 'BackupCore.ps1')     # Invoke-Setup uses Test-SkipFolderName from the core (the installer dot-sources it too)
foreach ($fn in 'Format-DriveLetter', 'Get-DailyTimes', 'Merge-MarkerIds', 'Invoke-Setup', 'Get-DefaultSkips', 'Get-SkipSummary') {
    $def = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $fn }, $true)
    $text = $def.Extent.Text.Replace('$PSScriptRoot', '$Root')
    if ($fn -eq 'Invoke-Setup') {
        $before = $text
        $text = [regex]::Replace($text, '(?s)\$id = \[Security\.Principal\.WindowsIdentity\]::GetCurrent\(\).*?throw ''Administrator rights are required for this step\.''\s*\}', '')
        $text = [regex]::Replace($text, '&\s*wevtutil\.exe[^\r\n]*\r?\n\s*if \(\$LASTEXITCODE -ne 0\)[^\r\n]*', '')
        if ($text -eq $before) { throw 'could not patch the admin-only lines out of Invoke-Setup - update this test' }
    }
    . ([scriptblock]::Create($text))
}
function Mk($n) {
    $d = Join-Path $work $n; New-Item -ItemType Directory $d -Force | Out-Null
    $l = (90..68 | ForEach-Object { [char]$_ + ':' } | Where-Object { -not (Test-Path "$_\") -and (@([IO.DriveInfo]::GetDrives().Name) -notcontains "$_\") } | Select-Object -First 1)
    & subst.exe $l $d | Out-Null; $script:L += $l; return $l
}
function Marker($l) { $p = "$l\.rit-backup\marker.json"; if (Test-Path $p) { Get-Content $p -Raw | ConvertFrom-Json } else { $null } }
function Cfg { Get-Content (Join-Path $InstallDir 'config.json') -Raw | ConvertFrom-Json }
$script:L = @(); $pass = 0; $fail = 0
function Chk($n, $c, $d = '') { if ($c) { $script:pass++; Write-Host "  PASS  $n" -ForegroundColor DarkGreen } else { $script:fail++; Write-Host "  FAIL  $n  $d" -ForegroundColor Red } }
$src = Join-Path $work 'PC\Docs'; New-Item -ItemType Directory $src -Force | Out-Null
$me = "$env:USERDOMAIN\$env:USERNAME"
try {
    $A = Mk 'A'; $B = Mk 'B'; $C = Mk 'C'
    $r = Invoke-Setup -Source $src -Letters $A -RunAsUser $me
    $cfg = Cfg; $mA = Marker $A
    Chk '1. first setup with drive A: new set ID, marker + config written' ($r.ok -and $cfg.BackupId -and $mA.BackupId -eq $cfg.BackupId -and @($mA.BackupIds) -contains $cfg.BackupId -and @($cfg.Drives).Count -eq 1)
    $set = $cfg.BackupId; $idA = $mA.DriveId
    $r = Invoke-Setup -Source $src -Letters $B -RunAsUser $me
    $cfg = Cfg; $mB = Marker $B
    Chk '2. adding drive B later: SAME set ID (so A and B are interchangeable)' ($cfg.BackupId -eq $set -and $mB.BackupId -eq $set -and $mB.DriveId -ne $idA)
    Chk '2. config now lists both drives, each with its own DriveId' (@($cfg.Drives).Count -eq 2 -and @($cfg.Drives.DriveId | Select-Object -Unique).Count -eq 2)
    Chk '2. drive A kept its marker and DriveId' ((Marker $A).DriveId -eq $idA)
    $r = Invoke-Setup -Source $src -Letters "$A,$B" -RunAsUser $me
    $cfg = Cfg
    Chk '3. re-running with both drives ticked changes nothing (2 drives, same set, same DriveIds)' (@($cfg.Drives).Count -eq 2 -and $cfg.BackupId -eq $set -and (Marker $A).DriveId -eq $idA -and (Marker $B).DriveId -eq $mB.DriveId)
    $other = [guid]::NewGuid().ToString()
    New-Item -ItemType Directory "$C\.rit-backup" -Force | Out-Null
    (@{ BackupId = $other; ComputerName = 'OTHERPC'; DriveId = 'c-drive' } | ConvertTo-Json) | Set-Content "$C\.rit-backup\marker.json"
    $r = Invoke-Setup -Source $src -Letters $C -RunAsUser $me
    $mC = Marker $C; $cfg = Cfg
    Chk "4. a drive that belongs to another PC's set keeps that set AND joins ours" ($r.ok -and @($mC.BackupIds) -contains $other -and @($mC.BackupIds) -contains $set -and $mC.DriveId -eq 'c-drive' -and $mC.ComputerName -eq 'OTHERPC')
    Chk '4. this PC kept its own set ID (the other set did not take over)' ($cfg.BackupId -eq $set -and @($cfg.Drives).Count -eq 3)
    $D = Mk 'D'; $E = Mk 'E'
    $bad = $false; $null = New-Item -ItemType Directory "$E\data" -Force
    try { Invoke-Setup -Source "$E\data" -Letters "$D,$E" -RunAsUser $me | Out-Null } catch { $bad = $true }
    Chk '5. a source folder on one of the chosen drives is refused...' $bad
    Chk '5. ...and NO marker was written to the other chosen drive' (-not (Test-Path "$D\.rit-backup"))
    $bad = $false
    try { Invoke-Setup -Source $src -Letters "$D,$env:SystemDrive" -RunAsUser $me | Out-Null } catch { $bad = $true }
    Chk '6. the system drive is refused, and the other chosen drive stays untouched' ($bad -and -not (Test-Path "$D\.rit-backup"))
    $F = Mk 'F'; $G = Mk 'G'; $old = [guid]::NewGuid().ToString()
    New-Item -ItemType Directory "$F\.rit-backup" -Force | Out-Null
    (@{ BackupId = $old; ComputerName = 'PC'; CreatedUtc = '2026-10-01T00:00:00Z' } | ConvertTo-Json) | Set-Content "$F\.rit-backup\marker.json"
    (@{ SourcePath = $src; BackupId = $old; DriveName = 'Old Stick'; DailyAt = '12:30'; InstalledUtc = '2026-10-01T00:00:00Z' } | ConvertTo-Json) | Set-Content (Join-Path $InstallDir 'config.json')
    $r = Invoke-Setup -Source $src -Letters $G -RunAsUser $me
    $cfg = Cfg
    Chk '7. upgrading an older single-drive install: its set ID is kept, the second drive joins it' ($cfg.BackupId -eq $old -and (Marker $G).BackupId -eq $old)
    Chk '7. the old drive stays on the list (by name) next to the new one' (@($cfg.Drives).Count -eq 2 -and (@($cfg.Drives | Where-Object { $_.Name -eq 'Old Stick' }).Count -eq 1))
    Chk "7. the old drive's marker (old format) is untouched until it is plugged in again" ((Marker $F).BackupId -eq $old -and -not (Marker $F).BackupIds)

    # ---------------------------------------------------------------------------------------------------------
    # Folders to skip (whole-profile backup): stored in the config, validated, defaults, summary line
    # ---------------------------------------------------------------------------------------------------------
    Write-Host "`n== skipped folders" -ForegroundColor Cyan
    $Strings = Get-Content (Join-Path $Root 'strings.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $H = Mk 'H'
    $r = Invoke-Setup -Source $src -Letters $H -RunAsUser $me -Exclude 'Videos|Music'
    Chk 'skip: the chosen folders are stored in config.json' ($r.ok -and (@((Cfg).ExcludeFolders) -join ',') -eq 'Videos,Music')
    $r = Invoke-Setup -Source $src -Letters $H -RunAsUser $me -Exclude 'Videos'
    Chk 'skip: one folder is stored as a one-item list' ((@((Cfg).ExcludeFolders) -join ',') -eq 'Videos' -and @((Cfg).ExcludeFolders).Count -eq 1)
    $r = Invoke-Setup -Source $src -Letters $H -RunAsUser $me -Exclude ' Pictures | Pictures |'
    Chk 'skip: blanks and repeats are tidied (trimmed, unique)' ((@((Cfg).ExcludeFolders) -join ',') -eq 'Pictures')
    $r = Invoke-Setup -Source $src -Letters $H -RunAsUser $me
    Chk 'skip: no skipped folders is stored as an empty list (and replaces the old choice)' (@((Cfg).ExcludeFolders).Count -eq 0)
    $r = Invoke-Setup -Source $src -Letters $H -RunAsUser $me -Exclude 'Videos'
    $cfgBefore = Get-Content (Join-Path $InstallDir 'config.json') -Raw
    $J = Mk 'J'
    foreach ($badName in '..', 'a\b', 'Vid*', 'C:', 'x.') {
        $bad = $false
        try { Invoke-Setup -Source $src -Letters $J -RunAsUser $me -Exclude "Music|$badName" | Out-Null } catch { $bad = $true }
        Chk "skip: unusable name '$badName' is refused" $bad
    }
    Chk 'skip: ...and a refused setup wrote NOTHING (no marker on the drive, config unchanged)' (-not (Test-Path "$J\.rit-backup") -and (Get-Content (Join-Path $InstallDir 'config.json') -Raw) -eq $cfgBefore)
    $P = Mk 'P'; New-Item -ItemType Directory "$P\Users\Bob\Videos", "$P\Users\Bob\Documents", "$P\Users\Bob\Desktop" -Force | Out-Null
    Chk 'skip defaults: a profile with a Videos folder starts with Videos skipped (and not Music: it does not exist)' ((@(Get-DefaultSkips "$P\Users\Bob") -join ',') -eq 'Videos')
    New-Item -ItemType Directory "$P\Users\Bob\Music" | Out-Null
    Chk 'skip defaults: Videos and Music both skipped when both exist' ((@(Get-DefaultSkips "$P\Users\Bob") -join ',') -eq 'Videos,Music')
    Chk 'skip defaults: nothing is skipped by default for Documents or any non-profile folder' (@(Get-DefaultSkips "$P\Users\Bob\Documents").Count -eq 0 -and @(Get-DefaultSkips $src).Count -eq 0)
    Chk 'summary: a whole-profile backup always says AppData is not backed up' ((Get-SkipSummary "$P\Users\Bob" @() $Strings.en) -eq 'Not backed up: AppData')
    Chk 'summary: ...and lists the chosen folders after it' ((Get-SkipSummary "$P\Users\Bob" @('Videos', 'Music') $Strings.en) -eq 'Not backed up: AppData, Videos, Music')
    Chk 'summary: a normal folder with nothing skipped shows no line at all' ((Get-SkipSummary $src @() $Strings.en) -eq '')
    $enKeys = @($Strings.en.PSObject.Properties.Name); $heKeys = @($Strings.he.PSObject.Properties.Name)
    Chk 'strings: English and Hebrew have exactly the same keys' (-not (Compare-Object $enKeys $heKeys)) ((Compare-Object $enKeys $heKeys | ForEach-Object { $_.InputObject }) -join ',')
    Chk 'strings: the new window texts exist' ((@('profile', 'skipBtn', 'skipTitle', 'skipHint', 'skipping', 'ok', 'cancel') | Where-Object { $enKeys -notcontains $_ }).Count -eq 0)

    # ---------------------------------------------------------------------------------------------------------
    # The desktop icon / Start menu entry (a tester reported "we couldn't find the icon"): created in BOTH places, verified,
    # never left missing by a failure, and the wrong-account situation is detected.
    # ---------------------------------------------------------------------------------------------------------
    Write-Host "`n== icon + account checks" -ForegroundColor Cyan
    $Strings = Get-Content (Join-Path $Root 'strings.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $InstalledScript = 'C:\ProgramData\RIT-UsbBackup\Install-UsbBackup.ps1'; $UserDataDir = Join-Path $work 'userdata'
    foreach ($fn in 'Install-AppShortcuts', 'Get-SignedInUserMismatch') {
        $def = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $fn }, $true)
        Chk "the installer defines $fn" ($null -ne $def)
        . ([scriptblock]::Create($def.Extent.Text))
    }
    $desk = Join-Path $work 'Desktop'; $start = Join-Path $work 'StartMenu'
    New-Item -ItemType Directory $desk, $start -Force | Out-Null
    $r = Install-AppShortcuts 'en' $desk $start
    $en = $Strings.en.shortcutName + '.lnk'; $he = $Strings.he.shortcutName + '.lnk'
    Chk 'icon: created on the Desktop AND in the Start menu, and reported as such' ($r.Desktop -eq (Join-Path $desk $en) -and $r.StartMenu -eq (Join-Path $start $en) -and (Test-Path $r.Desktop) -and (Test-Path $r.StartMenu) -and $r.Errors.Count -eq 0)
    $lnk = (New-Object -ComObject WScript.Shell).CreateShortcut($r.Desktop)
    Chk 'icon: it opens the installed window script with -Manage (and does NOT force a language)' ($lnk.Arguments -like '*Install-UsbBackup.ps1*-Manage*' -and $lnk.Arguments -notlike '*-Lang*')
    $r = Install-AppShortcuts 'he' $desk $start
    Chk 'icon: switching language swaps the icon in both places (the Hebrew one exists, the English one is gone)' ((Test-Path (Join-Path $desk $he)) -and (Test-Path (Join-Path $start $he)) -and -not (Test-Path (Join-Path $desk $en)) -and -not (Test-Path (Join-Path $start $en)))
    # a failure must never leave the user with NO icon: the old icon is only removed after the new one is confirmed
    Remove-Item (Join-Path $desk $he) -Force
    $s1 = (New-Object -ComObject WScript.Shell).CreateShortcut((Join-Path $desk $en)); $s1.TargetPath = 'C:\Windows\notepad.exe'; $s1.Save()
    New-Item -ItemType Directory (Join-Path $desk $he) | Out-Null        # a FOLDER sits where the new Hebrew icon must go -> creating it fails
    $r = Install-AppShortcuts 'he' $desk $start
    Chk 'icon: when the Desktop icon cannot be created, the OLD icon is left in place' ((Test-Path (Join-Path $desk $en)) -and $null -eq $r.Desktop)
    Chk 'icon: ...the failure is reported, and the Start menu entry is still made' ($r.Errors.Count -ge 1 -and $r.Errors[0] -like 'Desktop:*' -and (Test-Path (Join-Path $start $he)))
    Chk 'icon: ...and the error is written to icon-errors.txt for support' ((Test-Path (Join-Path $UserDataDir 'icon-errors.txt')) -and (Get-Content (Join-Path $UserDataDir 'icon-errors.txt') -Raw) -like '*Desktop:*')
    $r = Install-AppShortcuts 'en' (Join-Path $work 'no such desktop') $start
    Chk 'icon: a missing Desktop folder is reported honestly (not claimed), Start menu still works' ($null -eq $r.Desktop -and $r.StartMenu -and (Test-Path $r.StartMenu))
    $r = Install-AppShortcuts 'en' (Join-Path $work 'no desktop') (Join-Path $work 'no start')
    Chk 'icon: when NEITHER location works, nothing is claimed' ($null -eq $r.Desktop -and $null -eq $r.StartMenu -and $r.Errors.Count -eq 2)
    $m = Get-SignedInUserMismatch -SignedIn 'PC\bob' -Running 'PC\adminuser'
    Chk 'account: running as a different account than the signed-in person is detected' ($m -and $m.Running -eq 'PC\adminuser' -and $m.SignedIn -eq 'PC\bob')
    Chk 'account: the same account (any letter case) is not flagged' ($null -eq (Get-SignedInUserMismatch -SignedIn 'PC\Bob' -Running 'pc\bob'))
}
catch { $script:fail++; Write-Host "  FAIL  the test run itself crashed: $($_.Exception.Message)" -ForegroundColor Red }
finally {
    foreach ($x in $script:L) { & subst.exe $x /D | Out-Null }
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host ''
Write-Host ("RESULT: {0} passed, {1} failed" -f $pass, $fail) -ForegroundColor $(if ($fail -eq 0) { 'Green' } else { 'Red' })
exit ([int]($fail -gt 0))