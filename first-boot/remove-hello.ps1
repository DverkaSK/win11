# Turn Windows Hello (PIN) off for good and sign in with the account password. Run elevated.
# Check the password FIRST (Win+L -> Sign-in options -> key icon): once the PIN is gone it is the only way in,
# and the built-in Administrator is disabled. setup.ps1 calls this when NoWindowsHello = $true.
#   1. the password option is shown at sign-in ("only allow Windows Hello sign-in" -> off)
#   2. policies: Windows never offers to set up Hello / a PIN again
#   3. the PIN tile is switched off at sign-in (NGC credential provider disabled)
#   4. the existing PIN containers (Ngc) are deleted; they belong to SYSTEM, so a one-shot SYSTEM task does it
# The account must be LOCAL: a Microsoft-linked one keeps its password at Microsoft and it cannot be set here.
$ErrorActionPreference = 'Stop'

Set-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\PasswordLess\Device' -Name DevicePasswordLessBuildVersion -Value 0 -Type DWord

$pol = 'HKLM:\SOFTWARE\Policies\Microsoft\PassportForWork'
if (-not (Test-Path $pol)) { New-Item $pol -Force | Out-Null }   # -Force on an existing key would empty it
Set-ItemProperty $pol -Name Enabled -Value 0 -Type DWord
Set-ItemProperty $pol -Name DisablePostLogonProvisioning -Value 1 -Type DWord

# Without this the lock screen keeps showing a (dead) PIN tile: switch off the NGC credential provider itself.
$cp = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Authentication\Credential Providers\{D6886603-9D2F-4EB2-B667-1971041FA96B}'
if (Test-Path $cp) { New-ItemProperty $cp -Name Disabled -PropertyType DWord -Value 1 -Force | Out-Null }

$ngc = "$env:windir\ServiceProfiles\LocalService\AppData\Local\Microsoft\Ngc"
$name = 'remove-hello-ngc'
$cmd = "Get-ChildItem -LiteralPath '$ngc' -Force | Remove-Item -Recurse -Force"
$act = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -Command `"$cmd`""
Register-ScheduledTask $name -Action $act -User 'NT AUTHORITY\SYSTEM' -RunLevel Highest -Force | Out-Null
try {
    Start-ScheduledTask $name
    $t = (Get-Date).AddSeconds(60)
    while ((Get-ScheduledTask $name).State -eq 'Running' -and (Get-Date) -lt $t) { Start-Sleep -Milliseconds 500 }
    Start-Sleep 1
    $res = (Get-ScheduledTaskInfo $name).LastTaskResult
} finally { Unregister-ScheduledTask $name -Confirm:$false }
"Windows Hello: password sign-in on, Hello policies off, PIN containers removed (task result $res). Sign out to see it."
