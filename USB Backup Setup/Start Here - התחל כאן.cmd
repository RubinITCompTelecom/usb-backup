@echo off
REM ============================================================================
REM  Start Here  -  double-click this to set up automatic USB backup.
REM
REM  Opens the setup window (English or Hebrew). Nothing to type: pick the folder
REM  to back up and the USB drive, then click the green button.
REM
REM  Keep the "files" folder next to this file - it holds the program.
REM  (Kept ASCII-only on purpose; only the file NAME of this launcher is bilingual.)
REM ============================================================================
set "SETUP=%~dp0files\Install-UsbBackup.ps1"

if not exist "%SETUP%" (
  echo(
  echo   The "files" folder was not found next to this file.
  echo   Please copy the WHOLE "USB Backup Setup" folder, not just this file.
  echo(
  pause
  exit /b 1
)

start "" powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%SETUP%"
exit /b 0