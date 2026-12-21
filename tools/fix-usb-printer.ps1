# A USB printer is plugged in, its scanner works, the driver is in the driver store, yet Windows shows no printer:
# "USB printing support" (usbprint) never got the printer's model from it (it was off or asleep when Windows asked),
# so there is no USB001 port and no queue. Restarting that USB interface makes Windows ask again, and the queue
# appears with the vendor driver. Seen with a Pantum M6500. Run elevated.
#   -Name  part of the device name to restart (default: every USB printing interface without a printer behind it)
param([string]$Name)
$ErrorActionPreference = 'Stop'

$usb = Get-PnpDevice -PresentOnly | Where-Object { $_.Service -eq 'usbprint' -or $_.FriendlyName -match 'USB принтера|USB Printing Support' }
if ($Name) { $usb = Get-PnpDevice -PresentOnly | Where-Object { $_.FriendlyName -like "*$Name*" -and $_.Class -eq 'USB' } }
$printers = Get-PnpDevice -PresentOnly | Where-Object { $_.InstanceId -like 'USBPRINT\*' }
$todo = @($usb | Where-Object {
    $id = $_.InstanceId
    $kids = (Get-PnpDeviceProperty -InstanceId $id -KeyName DEVPKEY_Device_Children -ErrorAction SilentlyContinue).Data
    $Name -or -not ($kids | Where-Object { $_ -like 'USBPRINT\*' -and $_ -in $printers.InstanceId })
})
if (-not $todo.Count) { Write-Host 'Every USB printing interface already has its printer.'; return }

foreach ($d in $todo) {
    Write-Host "Restarting $($d.FriendlyName) ($($d.InstanceId))"
    pnputil /restart-device "$($d.InstanceId)" | Out-Null
}
Start-Sleep 8
pnputil /scan-devices | Out-Null
Start-Sleep 5
Get-Printer | Where-Object PortName -like 'USB*' | Format-Table Name, DriverName, PortName, PrinterStatus -AutoSize
if (-not (Get-PrinterPort | Where-Object Name -like 'USB*')) {
    Write-Host 'Still no USB port: turn the printer on (wake it up) or replug its cable, then run this again.' -ForegroundColor Yellow
}
