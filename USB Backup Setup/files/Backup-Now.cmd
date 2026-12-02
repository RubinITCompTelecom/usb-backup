@echo off
REM ============================================================================
REM  Backup-Now.cmd  -  technician shortcut: run a backup immediately, without
REM  waiting for the plug-in / daily trigger. (Users have the desktop icon
REM  "USB Backup" with a "Back up now" button instead.) Requires the tool to be
REM  installed already (run the "Start Here" launcher first).
REM ============================================================================
powershell -NoProfile -ExecutionPolicy Bypass -File "%ProgramData%\RIT-UsbBackup\Backup-ToUsb.ps1" -SettleSeconds 0
echo(
echo ==== Done (exit code %errorlevel%: 0 = ok, 1 = failed, 2 = already running). ====
echo Log:    %LocalAppData%\RIT-UsbBackup\backup.log
echo Status: %LocalAppData%\RIT-UsbBackup\status.json
pause
