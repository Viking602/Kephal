//go:build windows

package platform

import "context"

const windowsToastScript = `
$ErrorActionPreference = 'Stop'
[Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime] | Out-Null
[Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime] | Out-Null
$xml = New-Object Windows.Data.Xml.Dom.XmlDocument
$xml.LoadXml('<toast><visual><binding template="ToastText02"><text id="1"></text><text id="2"></text></binding></visual></toast>')
$nodes = $xml.GetElementsByTagName('text')
$nodes.Item(0).AppendChild($xml.CreateTextNode($env:KEPHAL_NOTIFY_TITLE)) | Out-Null
$nodes.Item(1).AppendChild($xml.CreateTextNode($env:KEPHAL_NOTIFY_BODY)) | Out-Null
$toast = [Windows.UI.Notifications.ToastNotification]::new($xml)
[Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($env:KEPHAL_NOTIFY_APP).Show($toast)
`

func sendPlatformNotification(ctx context.Context, spec NotifySpec) error {
	argv := []string{"powershell", "-NoProfile", "-NonInteractive", "-Command", windowsToastScript}
	extraEnv := []string{
		"KEPHAL_NOTIFY_APP=" + spec.AppName,
		"KEPHAL_NOTIFY_TITLE=" + spec.Title,
		"KEPHAL_NOTIFY_BODY=" + spec.Body,
	}
	return runNotifyCommand(ctx, argv, extraEnv)
}
