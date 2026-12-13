# Remove OneDrive completely (the user never uses it). Run elevated on the NEW Windows; setup.ps1 calls it.
# Order matters:
#   1. Stop OneDrive FIRST. Moving files while it runs syncs the move to the cloud as a delete.
#   2. Move only files that really are on disk. Cloud-only placeholders (Offline / RecallOnDataAccess) can't be
#      moved without downloading them; uninstall drops them locally, but they stay in the cloud (onedrive.live.com).
#      2026-12-13: the new profile's OneDrive folder held only such placeholders; the old disk held nothing.
#   3. Uninstall, then clean up: MSIX, Run key, env var, Explorer nav pane, Start menu, tasks, policy against reinstall.
param([string]$KeepDir = (Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'OneDrive (старое)'))
$ErrorActionPreference = 'Continue'
$od = if ($env:OneDrive) { $env:OneDrive } else { Join-Path $env:USERPROFILE 'OneDrive' }

Get-Process OneDrive -ErrorAction SilentlyContinue | Stop-Process -Force; Start-Sleep 2

if (Test-Path $od) {
    $cloudOnly = 0x1000 -bor 0x400000 -bor 0x40000   # Offline | RecallOnDataAccess | RecallOnOpen
    $junk = 'desktop.ini', 'Начало работы с OneDrive.pdf', 'Getting started with OneDrive.pdf', 'Личный сейф.lnk', 'Personal Vault.lnk'
    $files = Get-ChildItem $od -Recurse -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -notin $junk -and $_.Name -notlike '.*' }
    foreach ($f in $files) {
        if ([int]$f.Attributes -band $cloudOnly) { Write-Host "cloud-only, left in the cloud: $($f.FullName.Substring($od.Length + 1))"; continue }
        $to = Join-Path $KeepDir $f.FullName.Substring($od.Length + 1)
        New-Item -ItemType Directory -Force (Split-Path $to) | Out-Null
        Move-Item -LiteralPath $f.FullName -Destination $to -Force
        Write-Host "kept: $to"
    }
}

$setup = Get-ChildItem "$env:LOCALAPPDATA\Microsoft\OneDrive" -Recurse -Filter OneDriveSetup.exe -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty FullName
foreach ($s in @($setup, "$env:SystemRoot\System32\OneDriveSetup.exe", "$env:SystemRoot\SysWOW64\OneDriveSetup.exe")) {
    if ($s -and (Test-Path $s)) { Start-Process $s -ArgumentList '/uninstall' -Wait; Write-Host "uninstalled via $s"; break }
}
Get-AppxPackage -Name Microsoft.OneDriveSync | ForEach-Object { Remove-AppxPackage $_.PackageFullName; Write-Host "removed $($_.Name)" }
Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue | Where-Object DisplayName -eq 'Microsoft.OneDriveSync' |
    ForEach-Object { Remove-AppxProvisionedPackage -Online -PackageName $_.PackageName | Out-Null; Write-Host 'deprovisioned OneDriveSync' }

# Leftovers. FileSyncShell64.dll stays loaded in explorer: the LocalAppData folder may only go after a reboot.
if (Test-Path $od) { if (-not (Get-ChildItem $od -Recurse -File -Force | Where-Object { $_.Name -notin 'desktop.ini' -and $_.Name -notlike '.*' })) { Remove-Item $od -Recurse -Force } else { Write-Host "NOT removed, still has files: $od" } }
Remove-Item "$env:LOCALAPPDATA\Microsoft\OneDrive", "$env:ProgramData\Microsoft OneDrive", "$env:APPDATA\Microsoft\Windows\Start Menu\Programs\OneDrive.lnk" -Recurse -Force -ErrorAction SilentlyContinue
Remove-ItemProperty HKCU:\Software\Microsoft\Windows\CurrentVersion\Run -Name OneDrive -ErrorAction SilentlyContinue
[Environment]::SetEnvironmentVariable('OneDrive', $null, 'User')
foreach ($k in 'HKCU:\Software\Classes\CLSID\{018D5C66-4533-4307-9B53-224DE2ED1FE6}', 'HKCU:\Software\Classes\Wow6432Node\CLSID\{018D5C66-4533-4307-9B53-224DE2ED1FE6}') {
    New-Item $k -Force | Out-Null; Set-ItemProperty $k -Name 'System.IsPinnedToNameSpaceTree' -Value 0 -Type DWord }   # Explorer nav pane
Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object TaskName -like 'OneDrive*' | Unregister-ScheduledTask -Confirm:$false -ErrorAction SilentlyContinue
# Keep Windows from setting it up again (feature updates, new users).
$pol = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\OneDrive'
New-Item $pol -Force | Out-Null; Set-ItemProperty $pol -Name DisableFileSyncNGSC -Value 1 -Type DWord
reg load HKU\DEFUSER "$env:SystemDrive\Users\Default\NTUSER.DAT" 2>$null | Out-Null
if (-not $LASTEXITCODE) { reg delete 'HKU\DEFUSER\Software\Microsoft\Windows\CurrentVersion\Run' /v OneDriveSetup /f 2>$null | Out-Null; [gc]::Collect(); reg unload HKU\DEFUSER | Out-Null }
Write-Host 'OneDrive removed.'
