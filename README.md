# USB Backup

USB Backup copies one folder on a Windows PC to a USB drive, by itself, every time the drive is plugged in.
It needs no internet, no account and no subscription. Under the hood it is a PowerShell script that uses two
things Windows already has: `robocopy` to copy and Task Scheduler to run it.

Free under the MIT license. Made by Rubin IT Computers and Telecom.

![The setup window](screenshots/setup-en.png)

## Download

Get the zip from the [Releases page](../../releases/latest). Each release lists the file's SHA-256 checksum, so
you can check that what you downloaded is what we published (in PowerShell: `Get-FileHash <file>`).

This is still a young tool. Try it on one PC first, and keep a second copy of anything you can't replace. Once
the first backup has run, open the drive and copy a file back, so you know the restore works.

## Setting it up

You do this once on each PC.

1. Plug in the USB drive you want the backups on.
2. Unzip the download and open the **USB Backup Setup** folder. It can sit on the PC or on the USB drive itself.
3. Double-click **Start Here - התחל כאן.cmd**.
4. Pick the folder to back up: Documents, Desktop, Pictures, Downloads, your whole user folder, or any other
   folder. Then tick the USB drive (or drives) to back up to.
5. Click **Turn on automatic backup**. Windows asks for permission once. Click Yes.

Do this while signed in as the person who uses the PC, not as a separate administrator account. The backup runs
as whoever set it up.

The window has an English / עברית button, and the whole thing works in Hebrew, right to left:

![The setup window in Hebrew](screenshots/setup-he.png)

If you choose the whole user folder, Videos and Music are left out at first because they can fill a USB drive
fast. The window tells you this, and you can put them back in. AppData is always left out.

## What happens after that

The folder is copied to the drive:

- when you plug the drive in,
- when you sign in to Windows,
- at 12:30 AM, 12:30 PM and 6:30 PM, if the drive is still plugged in.

Only new and changed files are copied, so after the first run it is quick. Nothing is ever deleted from the drive.
When a file changes, the drive keeps the version before it too (one older version per file, not a full history).

You can use two or more drives and swap them. Each drive catches up on its own the next time it is plugged in.

A **USB Backup** icon goes on the desktop and in the Start menu. It opens this window:

![The window behind the desktop icon](screenshots/desktop-icon-window.png)

From here you can run a backup straight away, see when each drive was last backed up, or change the folder and
add drives.

## Getting files back

Plug the drive in and open it in File Explorer. Your files are in `RIT-Backup\<computer name>\<folder name>\`.
Copy back whatever you need.

The older version of a changed file is in `RIT-Backup\<computer name>\_Previous Versions\<folder name>\`.

## What it will not do

The backup only reads your folder. It writes only inside `RIT-Backup` on the USB drive and in its own log folder.
It never deletes, moves, renames or edits anything on the PC.

That is enforced in the code, not just promised:

- All writes go through a few guarded functions that refuse any path outside the backup area, including `..`
  tricks, other drives, network paths and alternate data streams.
- The backup engine has no delete, move or rename code in it.
- `robocopy` is always called with the same fixed set of switches, with your folder as the source. The switches
  that can change a source folder (`/MOV`, `/MOVE`, `/MIR`, `/PURGE` and so on) are never used, and junctions and
  symbolic links are not followed.
- Before it writes anything, it checks that the target is not the Windows drive, that your folder is not on the
  backup drive, and that none of the backup folders is a link to somewhere else. If something is off, it stops
  and says why.

### Tests

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File ".\tests\Test-BackupSafety.ps1"
powershell -NoProfile -ExecutionPolicy Bypass -File ".\tests\Test-SetupMultiDrive.ps1"
```

Neither needs administrator rights or touches your real files. They work in a temporary folder on a temporary
drive letter. The second one also registers a scheduled task called `RIT-test-setup-merge` for a moment and
removes it when it finishes. The first scans the code for forbidden commands, then runs real backups and checks after each one
that the source folder has not changed by a single byte. If you change the code, keep both passing. If you add a
safety rule, add a test that fails without it.

## How it knows which drive is yours

Drive letters change, so the tool doesn't rely on them. Each backup drive gets a small hidden file,
`.rit-backup\marker.json`, listing the PCs that back up to it. A drive can serve several PCs. Setting up a new PC
only adds to that file, so it can't break another PC's backups on the same drive.

## Where everything is

| What | Where |
|---|---|
| Your backed-up files | `<drive>\RIT-Backup\<computer name>\<folder name>\` |
| Older versions of changed files | `<drive>\RIT-Backup\<computer name>\_Previous Versions\<folder name>\` |
| The drive's marker (hidden) | `<drive>\.rit-backup\marker.json` |
| The program and its settings | `C:\ProgramData\RIT-UsbBackup\` |
| Log and last-backup status | `%LOCALAPPDATA%\RIT-UsbBackup\` |

## Limits

- The setup window only offers USB flash drives and USB external disks. The technician install below accepts any
  drive letter except the Windows drive, so it can also pair a second internal disk.
- It runs as the signed-in user, so it runs while that person is signed in. A locked screen is fine. Signed out
  is not. It does not wake a sleeping PC.
- A file that is open and locked (an open Word document, say) is tried again, then copied on the next run.
- A file that changes takes up to twice its size on the drive: the current copy plus the one before it.
- Needs Windows 10 or 11 with the Windows PowerShell 5.1 that comes with it.

## For technicians

```powershell
# install without the window: give the folder and the drive letter(s)
& ".\USB Backup Setup\files\Install-UsbBackup.ps1" -SourcePath "$env:USERPROFILE\Documents" -UsbDriveLetter E
# back up now (once installed)
& ".\USB Backup Setup\files\Backup-Now.cmd"
# remove it; add -RemoveMarker E: to unpair a drive
& ".\USB Backup Setup\files\Uninstall-UsbBackup.ps1"
```

Uninstalling removes the scheduled task, the desktop icon, the program folder and the log folder. It leaves the
files on your drives alone. Two things it does not undo yet: the **USB Backup** shortcut in the Start menu (delete
it by hand), and the Windows device event log that setup switches on so it can notice a drive being plugged in.
Run the uninstaller as the same person who set it up, or their desktop icon and log folder stay behind.

All the text in the windows, in both languages, is in `files\strings.json`. Corrections to the Hebrew are welcome.
The `.ps1` files are kept to plain ASCII on purpose: Windows PowerShell 5.1 can misread other characters in a
script saved without a byte-order mark, on a PC set to Hebrew.

### Using the engine without the installer

`BackupCore.ps1` also works on its own, for a one-off backup you run by hand and can run again to carry on where
it stopped. `Invoke-SafeBackup` takes these optional extras, which the installed backup doesn't use:

| Option | What it does |
|---|---|
| `-DriveRoot` | Takes a drive (`E:`), a folder on a drive (`E:\Backups`) or a network folder (`\\server\share\Backups`). Never the Windows drive, and a network path that leads back to this PC is refused. The folder must already exist. Files still go only inside `<place>\RIT-Backup\`. |
| `-DestName` | The folder name to use under `RIT-Backup\<PC>\` instead of the source folder's name, so two folders both called Documents can sit side by side. Each name keeps its own progress file. |
| `-ExcludeFiles` | File name patterns to skip, such as `*.ost`. |
| `-IncludeFiles` | Copy only files matching these patterns, such as one `.pst` file. Folders with nothing to copy are not created. |
| `-SkipCloudOnly` | Skip files that live only in the cloud (OneDrive Files On-Demand and the like), so the backup never downloads them. They are copied on a later run once they are on the disk. |
| `-OnFileProgress` | A script block called while each file is copied, with the file name and its percentage. Without it the copy runs quietly. |
| `-RetryCount`, `-RetryWaitSeconds` | How many times a file that fails to copy is retried (0 to 10, default 2) and how many seconds to wait between tries (0 to 30, default 5). Pass `-RetryCount 0 -RetryWaitSeconds 0` to log a failing file and move on without waiting. Numbers outside those ranges are refused. |

## No warranty

The software is provided as is, without warranty of any kind (see `LICENSE`). You are responsible for your own
backups and for checking that they work.
