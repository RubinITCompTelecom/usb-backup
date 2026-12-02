<#
.SYNOPSIS
    Shows a small Windows notification ("toast") with a title and a message. Dot-sourced by Backup-ToUsb.ps1.

.DESCRIPTION
    Display only: it reads and writes NO files. It first tries a real Windows toast (works on Windows 10/11 with no extra
    modules); if that fails for any reason it falls back to a tray balloon, and if that fails too it gives up quietly -
    a notification problem must never affect the backup. Pure ASCII (all text arrives as parameters).
#>
function Show-BackupToast {
    param([Parameter(Mandatory)][string]$Title, [Parameter(Mandatory)][string]$Body)
    try {
        [void][Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
        [void][Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime]
        $t = [Security.SecurityElement]::Escape($Title)
        $b = [Security.SecurityElement]::Escape($Body)
        $xml = New-Object Windows.Data.Xml.Dom.XmlDocument
        $xml.LoadXml("<toast><visual><binding template=""ToastGeneric""><text>$t</text><text>$b</text></binding></visual></toast>")
        $toast = New-Object Windows.UI.Notifications.ToastNotification $xml
        # PowerShell's own application id: always registered with Windows, so the toast is allowed to show
        $appId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
        [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($appId).Show($toast)
        Start-Sleep -Milliseconds 500        # let Windows take it before this hidden process exits
        return
    } catch { }
    try {
        Add-Type -AssemblyName System.Windows.Forms, System.Drawing
        $ni = New-Object System.Windows.Forms.NotifyIcon
        $ni.Icon = [System.Drawing.SystemIcons]::Information
        $ni.BalloonTipTitle = $Title
        $ni.BalloonTipText = $Body
        $ni.Visible = $true
        $ni.ShowBalloonTip(10000)
        Start-Sleep -Seconds 5
        $ni.Dispose()
    } catch { }
}
