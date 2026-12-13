# Audit: which HKCU (and HKLM policy) values differ between the OLD and the NEW system. Read-only.
#   From the OLD Windows (default):  old = live,    new = offline profile at TargetRoot.
#   From the NEW Windows, -OldRoot O: old = offline (O:\Users\<OldUser>, O:\Windows), new = live.
#     Give the old system partition a letter first, e.g.
#     Get-Partition -DiskNumber 2 -PartitionNumber 3 | Add-PartitionAccessPath -AccessPath O:\
# Use it to find tweaks that 06-apply-settings.ps1 / first-boot don't cover yet.
param([string]$OldRoot, [string]$OutCsv = "$env:TEMP\settings-diff.csv")
. "$PSScriptRoot\..\lib\common.ps1"
Assert-Admin
$cfg = Get-WinConfig
$userKeys = @(
    'Control Panel\Desktop', 'Control Panel\Colors', 'Control Panel\Mouse', 'Control Panel\Keyboard', 'Control Panel\International',
    'Control Panel\Cursors', 'Control Panel\Accessibility', 'Control Panel\Sound', 'Keyboard Layout',
    'Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced', 'Software\Microsoft\Windows\CurrentVersion\Themes',
    'Software\Microsoft\Windows\CurrentVersion\Explorer\Accent', 'Software\Microsoft\Windows\DWM',
    'Software\Microsoft\Windows\CurrentVersion\Search', 'Software\Microsoft\Windows\CurrentVersion\Explorer\CabinetState',
    'Software\Microsoft\Windows\CurrentVersion\Policies', 'Software\Microsoft\Windows\CurrentVersion\Lock Screen',
    'Software\Microsoft\Windows\CurrentVersion\GameDVR', 'Software\Microsoft\GameBar', 'Software\Microsoft\Multimedia\Audio',
    'Software\Microsoft\Windows\CurrentVersion\Explorer\Taskband', 'Software\Microsoft\TabletTip', 'Console', 'Software\Policies',
    'Software\Microsoft\Windows\CurrentVersion\Explorer\HideDesktopIcons', 'Software\Microsoft\Windows\CurrentVersion\Run', 'Environment',
    'Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager', 'Software\Microsoft\Windows\CurrentVersion\Notifications\Settings',
    'Software\Microsoft\Windows\CurrentVersion\PushNotifications', 'Software\Microsoft\Windows\CurrentVersion\UserProfileEngagement',
    'Software\Microsoft\Windows\CurrentVersion\Privacy', 'Software\Microsoft\Windows\CurrentVersion\AdvertisingInfo',
    'Software\Microsoft\Windows\CurrentVersion\SystemSettings', 'Software\Microsoft\Windows\Shell\Copilot',
    'Software\Microsoft\Input', 'Software\Microsoft\InputPersonalization', 'Software\Microsoft\Siuf', 'Software\Microsoft\Clipboard',
    'Software\Microsoft\Windows\CurrentVersion\Explorer\Serialize'
)
$machineKeys = @('Policies', 'Microsoft\Windows\CurrentVersion\Policies', 'Microsoft\PolicyManager\current\device')
$noise = 'Mru|Cache|LastUsed|Timestamp|TaskbarStateLastRun|Revision|Version$|BingFlight|ImageID|TranscodedImage'

$mounts = @()
if ($OldRoot) {
    Mount-Hive 'HKU\DIFFOLD' "$OldRoot\Users\$($cfg.OldUser)\NTUSER.DAT"; $mounts += 'HKU\DIFFOLD'
    Mount-Hive 'HKLM\DIFFOLDSOFT' "$OldRoot\Windows\System32\config\SOFTWARE"; $mounts += 'HKLM\DIFFOLDSOFT'
    $oldU = [Microsoft.Win32.Registry]::Users.OpenSubKey('DIFFOLD'); $newU = [Microsoft.Win32.Registry]::CurrentUser
    $oldM = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('DIFFOLDSOFT'); $newM = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SOFTWARE')
} else {
    Mount-Hive 'HKU\DIFFNEW' "$($cfg.NewProfile)\NTUSER.DAT"; $mounts += 'HKU\DIFFNEW'
    Mount-Hive 'HKLM\DIFFNEWSOFT' "$($cfg.TargetRoot)\Windows\System32\config\SOFTWARE"; $mounts += 'HKLM\DIFFNEWSOFT'
    $oldU = [Microsoft.Win32.Registry]::CurrentUser; $newU = [Microsoft.Win32.Registry]::Users.OpenSubKey('DIFFNEW')
    $oldM = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SOFTWARE'); $newM = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('DIFFNEWSOFT')
}
$rows = New-Object System.Collections.Generic.List[object]
function Show([object]$v) { if ($null -eq $v) { '<absent>' } elseif ($v -is [byte[]]) { [BitConverter]::ToString($v) } elseif ($v -is [array]) { $v -join '|' } else { [string]$v } }
function Open-Sub($base, [string]$rel) { try { $base.OpenSubKey($rel) } catch { $script:denied += "$($base.Name)\$rel"; $null } }   # some keys are ACL-protected
$script:denied = @()
function Walk($oldBase, $newBase, [string]$hive, [string]$rel) {
    $o = Open-Sub $oldBase $rel; $n = Open-Sub $newBase $rel
    if (-not $o -and -not $n) { return }
    $names = @(); if ($o) { $names += $o.GetValueNames() }; if ($n) { $names += $n.GetValueNames() }
    foreach ($name in ($names | Sort-Object -Unique)) {
        if ($name -match $noise) { continue }
        $ov = $null; if ($o) { $ov = $o.GetValue($name, $null, 'DoNotExpandEnvironmentNames') }   # plain assignment keeps byte[] intact
        $nv = $null; if ($n) { $nv = $n.GetValue($name, $null, 'DoNotExpandEnvironmentNames') }
        $os = Show $ov; $ns = Show $nv
        if ($os -ne $ns) { $rows.Add([pscustomobject]@{ Hive = $hive; Key = $rel; Name = $name; Old = $os; New = $ns }) }
    }
    $subs = @(); if ($o) { $subs += $o.GetSubKeyNames() }; if ($n) { $subs += $n.GetSubKeyNames() }
    foreach ($s in ($subs | Sort-Object -Unique)) { if ($s -notmatch $noise) { Walk $oldBase $newBase $hive "$rel\$s" } }
    if ($o) { $o.Close() }; if ($n) { $n.Close() }
}
try {
    foreach ($k in $userKeys) { Walk $oldU $newU 'HKCU' $k }
    foreach ($k in $machineKeys) { Walk $oldM $newM 'HKLM\SOFTWARE' $k }
} finally {
    foreach ($h in $oldU, $newU, $oldM, $newM) { if ($h -and $h.Name -match 'DIFF') { $h.Close() } }
    foreach ($m in $mounts) { Dismount-Hive $m }
}
$rows | Export-Csv $OutCsv -NoTypeInformation -Encoding UTF8
"differences: $($rows.Count) -> $OutCsv"
if ($script:denied) { "access denied (skipped): $($script:denied.Count)"; $script:denied | Select-Object -First 10 }
$rows | Group-Object Hive, Key | Sort-Object Count -Descending | Select-Object -First 30 Count, Name | Format-Table -AutoSize | Out-String
