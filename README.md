# USB Backup

USB Backup copies your important files to a USB drive by itself, every time you plug the drive in.

![The USB Backup setup window, with the Documents folder and one USB drive picked](screenshots/setup-en.png)

## Use it when

- You want a second copy of your files in case the computer breaks, is stolen or gets a virus.
- You don't want to remember to do it. After a 10-minute setup it runs on its own.
- You want no internet, no account and no monthly fee.

## What you need

- A Windows 10 or Windows 11 computer.
- A USB flash drive or USB external disk with enough free space for your files.
- To be signed in as the person who uses the computer (not a separate administrator account).
- About 10 minutes.

## Download

On the [Releases page](../../releases/latest), click the file whose name starts with **USB-Backup-Setup**.
It goes to your **Downloads** folder. Don't use the **Source code** files on that page.

## Steps

### 1. Unzip the download

Open your **Downloads** folder. Click the zip file once, then click **Extract all** at the top of the window. In the window that opens, click
**Extract**. A new folder opens with a folder called **USB Backup Setup** inside it.

![File Explorer with the downloaded zip file selected and the Extract all button marked](screenshots/step-1.png)

### 2. Plug in your USB drive

Plug in the drive you want the backups on.

![A drawing of a USB drive being plugged into a laptop](screenshots/step-2.png)

### 3. Open Start Here

Open the **USB Backup Setup** folder and double-click **Start Here - התחל כאן**. The setup window opens.
To see it in Hebrew, click **עברית** at the top right.

![The USB Backup Setup folder with the Start Here file marked](screenshots/step-3.png)

### 4. Pick the folder to back up

Under **Step 1**, click the folder that holds your important files, for example **Documents**.
**Whole user folder** backs up everything of yours.

![The setup window with the row of folder buttons marked](screenshots/step-4.png)

### 5. Tick your USB drive

Under **Step 2**, tick your USB drive. If you have two drives, tick both. You can swap them later.

![The setup window with the list of USB drives marked](screenshots/step-5.png)

### 6. Turn it on

Click the green **Turn on automatic backup** button. If Windows asks for permission, click **Yes**.
If it asks for a password instead, someone who knows the computer's administrator password types it in.

![The setup window with the green Turn on automatic backup button marked](screenshots/step-6.png)

## You are done when

A message says **Backup is on**, and a **USB Backup** icon is on your desktop.

![The Backup is on message](screenshots/done.png)

## Using it day to day

There is nothing to do. The first backup starts right after setup. After that it runs when you plug the drive in, when you sign in, and at 12:30 AM,
12:30 PM and 6:30 PM if the drive stays plugged in. Only new and changed files are copied, and nothing is ever
deleted from the drive.

To back up right away, or to see when each drive was last backed up, open the **USB Backup** icon on your desktop:

![The USB Backup window with the Back up now button and the last backup time for each drive](screenshots/desktop-icon-window.png)

## Getting your files back

Plug in the drive and open it. Open the **RIT-Backup** folder, then the folder with your computer's name, then
the folder you backed up (for example **Documents**, or your user name if you picked **Whole user folder**).
Copy back what you need.

If a file was changed, the version before the change is in the **_Previous Versions** folder, also inside the
folder with your computer's name.

Do this once after the first backup, with one file, so you know it works.

## If something goes wrong

- If the window says **No USB drive found**, plug the drive in and click **Refresh**.
- If you clicked No when Windows asked for permission, click the green button again and choose **Yes**.
- If a message says the backup did not finish, open the **USB Backup** icon on your desktop to see why.
  Nothing on your computer was changed.
- Still stuck? Ask your IT person, or open an issue on the Issues tab of this page.

## How to undo it

Your IT person can remove USB Backup with the uninstaller (see "For technicians" below). That removes the
program, the desktop icon and the schedule. The **USB Backup** shortcut in the Start menu stays and has to be
deleted by hand. The backed-up files on your USB drives are left alone.

---

## For technicians

USB Backup is a set of Windows PowerShell 5.1 scripts. It uses two things Windows already has: `robocopy` to
copy and Task Scheduler to run it. It needs no internet, no account and no subscription.

This is still a young tool. Try it on one PC first, and keep a second copy of anything you can't replace.

### Checking the download

Each release lists the file's SHA-256 checksum, so you can check that what you downloaded is what we published
(in PowerShell: `Get-FileHash <file>`).

### Setup details

- The **USB Backup Setup** folder can sit on the PC or on the USB drive itself.
- Run setup as the person who uses the PC, not as a separate administrator account. The backup runs as whoever
  set it up.
- If you choose the whole user folder, Videos and Music are left out at first because they can fill a USB drive
  fast. The window tells you this, and you can put them back in. AppData is always left out.
- Two or more drives can be used and swapped. Each drive catches up on its own the next time it is plugged in.
- When a file changes, the drive keeps the version before it too (one older version per file, not a full history).

The window in Hebrew, right to left:

![The setup window in Hebrew](screenshots/setup-he.png)

### What it will not do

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

### How it knows which drive is yours

Drive letters change, so the tool doesn't rely on them. Each backup drive gets a small hidden file,
`.rit-backup\marker.json`, listing the PCs that back up to it. A drive can serve several PCs. Setting up a new PC
only adds to that file, so it can't break another PC's backups on the same drive.

### Where everything is

| What | Where |
|---|---|
| Your backed-up files | `<drive>\RIT-Backup\<computer name>\<folder name>\` |
| Older versions of changed files | `<drive>\RIT-Backup\<computer name>\_Previous Versions\<folder name>\` |
| The drive's marker (hidden) | `<drive>\.rit-backup\marker.json` |
| The program and its settings | `C:\ProgramData\RIT-UsbBackup\` |
| Log and last-backup status | `%LOCALAPPDATA%\RIT-UsbBackup\` |

### Limits

- The setup window only offers USB flash drives and USB external disks. The technician install below accepts any
  drive letter except the Windows drive, so it can also pair a second internal disk.
- It runs as the signed-in user, so it runs while that person is signed in. A locked screen is fine. Signed out
  is not. It does not wake a sleeping PC.
- A file that is open and locked (an open Word document, say) is tried again, then copied on the next run.
- A file that changes takes up to twice its size on the drive: the current copy plus the one before it.
- Needs Windows 10 or 11 with the Windows PowerShell 5.1 that comes with it.

### Command line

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

### Tests

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File ".\tests\Test-BackupSafety.ps1"
powershell -NoProfile -ExecutionPolicy Bypass -File ".\tests\Test-SetupMultiDrive.ps1"
```

Neither needs administrator rights or touches your real files. They work in a temporary folder on a temporary
drive letter. The second one also registers a scheduled task called `RIT-test-setup-merge` for a moment and
removes it when it finishes. The first scans the code for forbidden commands, then runs real backups and checks
after each one that the source folder has not changed by a single byte. If you change the code, keep both
passing. If you add a safety rule, add a test that fails without it.

## License

Free under the MIT license, provided as is, without warranty of any kind (see `LICENSE`). You are responsible
for your own backups and for checking that they work. Made by Rubin IT Computers and Telecom.
