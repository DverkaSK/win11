# Make the NEW (live) Windows' notification settings match the OLD system, read from its disk (offline hives).
# Run elevated with the old system partition mounted, e.g. -OldRoot O:   Without -Apply it only reports.
# Covers: global toasts / lock-screen toasts, per-app notification switches (Notifications\Settings\<app>),
# Do-not-disturb rules kept in the registry, "suggestions/tips/welcome" notifications, Windows Security notifications,
# Explorer sync-provider ads, taskbar badges, notification policies. Full parity: a value absent on the old system is
# removed here. With -Apply the scopes are first exported to <BackupDir> (reg import to roll back). Sign out or reboot after.
# Not covered: the Do-not-disturb on/off toggle itself on 24H2+ lives in a binary CloudStore blob and is left alone.
param([Parameter(Mandatory)][string]$OldRoot, [string]$OldUser, [switch]$Apply,
      [string]$BackupDir = (Join-Path $env:USERPROFILE "Documents\notifications-backup-$(Get-Date -Format yyyyMMdd-HHmm)"))
$ErrorActionPreference = 'Continue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $OldUser) {
    foreach ($d in $here, (Split-Path $here)) { $f = Join-Path $d 'config.local.psd1'; if (Test-Path $f) { $OldUser = (Import-PowerShellDataFile $f).OldUser; break } }
}
if (-not $OldUser) { throw 'Give -OldUser (profile folder name on the old system)' }

# Hive, key, recurse into subkeys, regex of value names to take ('' = all)
$scopes = @(
    ,@('USER', 'Software\Microsoft\Windows\CurrentVersion\Notifications', $true, '')
    ,@('USER', 'Software\Microsoft\Windows\CurrentVersion\PushNotifications', $false, '^(ToastEnabled|LockScreenToastEnabled|NoToastApplicationNotification|NoCloudApplicationNotification)$')
    ,@('USER', 'Software\Microsoft\Windows\CurrentVersion\UserProfileEngagement', $false, '')
    ,@('USER', 'Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager', $false, '^(SubscribedContent-\d+Enabled|SoftLandingEnabled|SystemPaneSuggestionsEnabled)$')
    ,@('USER', 'Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced', $false, '^(ShowSyncProviderNotifications|TaskbarBadges)$')
    ,@('USER', 'Software\Policies\Microsoft\Windows\CurrentVersion\PushNotifications', $false, '')
    ,@('USER', 'Software\Policies\Microsoft\Windows\Explorer', $false, '^DisableNotificationCenter$')
    ,@('SOFTWARE', 'Policies\Microsoft\Windows\CurrentVersion\PushNotifications', $false, '')
    ,@('SOFTWARE', 'Policies\Microsoft\Windows\Explorer', $false, '^DisableNotificationCenter$')
    ,@('SOFTWARE', 'Microsoft\Windows Defender Security Center', $true, 'Notification|^DisableNotifications$|^DisableEnhancedNotifications$')
    ,@('SOFTWARE', 'Policies\Microsoft\Windows Defender Security Center\Notifications', $false, '')
)
# Counters and timestamps Windows writes on its own: never compared
$skip = '^(PeriodicNotificationCount|LastNotificationAddedTime|PeriodicInteractionCount|QuietHoursTelemetryLastRun|DatabaseMigrationCompleted|.*Telemetry.*|.*Timestamp.*|.*LastRun.*|FirstRunTime)$'

reg load HKLM\NTFOLDSOFT "$OldRoot\Windows\System32\config\SOFTWARE" | Out-Null
reg load HKU\NTFOLDUSER "$OldRoot\Users\$OldUser\NTUSER.DAT" | Out-Null
function Get-Base([string]$hive, [bool]$old) {
    switch ($hive) {
        'SOFTWARE' { if ($old) { 'HKEY_LOCAL_MACHINE\NTFOLDSOFT' } else { 'HKEY_LOCAL_MACHINE\SOFTWARE' } }
        'USER' { if ($old) { 'HKEY_USERS\NTFOLDUSER' } else { 'HKEY_CURRENT_USER' } }
    }
}
# Returns @{ 'subkey|name' = @{Value; Kind} } for one scope
function Read-Scope([string]$base, [string]$key, [bool]$recurse, [string]$filter) {
    $out = @{}
    $walk = {
        param($rel)
        $p = "Registry::$base\$key" + $(if ($rel) { "\$rel" } else { '' })
        if (-not (Test-Path -LiteralPath $p)) { return }
        $k = Get-Item -LiteralPath $p
        foreach ($n in $k.GetValueNames()) {
            if ($n -match $skip -or ($filter -and $n -notmatch $filter)) { continue }
            $out["$rel|$n"] = @{ Value = $k.GetValue($n, $null, 'DoNotExpandEnvironmentNames'); Kind = $k.GetValueKind($n) }
        }
        if ($recurse) { foreach ($s in $k.GetSubKeyNames()) { & $walk $(if ($rel) { "$rel\$s" } else { $s }) } }
    }
    & $walk ''
    $out
}
function Show($v) { if ($null -eq $v) { '<absent>' } elseif ($v.Value -is [byte[]]) { ($v.Value | ForEach-Object { '{0:X2}' -f $_ }) -join '' } else { [string]$v.Value } }

$diffs = @()
try {
    foreach ($s in $scopes) {
        $o = Read-Scope (Get-Base $s[0] $true) $s[1] $s[2] $s[3]
        $n = Read-Scope (Get-Base $s[0] $false) $s[1] $s[2] $s[3]
        foreach ($id in (@($o.Keys) + @($n.Keys) | Sort-Object -Unique)) {
            if ((Show $o[$id]) -ne (Show $n[$id])) {
                $rel, $name = $id -split '\|', 2
                $diffs += [pscustomobject]@{ Hive = $s[0]; Key = ($s[1] + $(if ($rel) { "\$rel" } else { '' })); Scope = $s[1]; Name = $name
                                             Old = (Show $o[$id]); New = (Show $n[$id]); OldRaw = $o[$id] }
            }
        }
    }
} finally {
    [gc]::Collect(); [gc]::WaitForPendingFinalizers(); Start-Sleep 1
    foreach ($h in 'HKU\NTFOLDUSER', 'HKLM\NTFOLDSOFT') { reg unload $h 2>$null | Out-Null; if ($LASTEXITCODE) { Start-Sleep 2; [gc]::Collect(); reg unload $h | Out-Null } }
}
"--- Differences: $($diffs.Count)"
$diffs | Format-Table Hive, Key, Name, Old, New -AutoSize | Out-String -Width 260
if (-not $Apply -or -not $diffs) { if (-not $Apply) { 'Report only. Rerun with -Apply to make the new system match.' }; return }

New-Item -ItemType Directory -Force $BackupDir | Out-Null
foreach ($s in ($diffs | Select-Object -Unique Hive, Scope)) {
    $live = "$(Get-Base $s.Hive $false)\$($s.Scope)"
    if (Test-Path -LiteralPath "Registry::$live") { reg export $live (Join-Path $BackupDir ((($s.Hive + '_' + $s.Scope) -replace '[\\ ]', '_') + '.reg')) /y | Out-Null }
}
"backup: $BackupDir"
foreach ($d in $diffs) {
    $path = "Registry::$(Get-Base $d.Hive $false)\$($d.Key)"
    try {
        if ($null -eq $d.OldRaw) { Remove-ItemProperty -LiteralPath $path -Name $d.Name -ErrorAction Stop; "removed $($d.Key)\$($d.Name)" }
        else {
            if (-not (Test-Path -LiteralPath $path)) { New-Item -Path $path -Force | Out-Null }
            if ($d.Name -eq '') {   # a key's default value: New-ItemProperty cannot write it
                $t = @{ DWord = 'REG_DWORD'; String = 'REG_SZ'; ExpandString = 'REG_EXPAND_SZ'; QWord = 'REG_QWORD' }[[string]$d.OldRaw.Kind]
                reg add ($path -replace '^Registry::', '') /ve /t $t /d $d.OldRaw.Value /f | Out-Null; if ($LASTEXITCODE) { throw "reg add exit $LASTEXITCODE" }
            } else { New-ItemProperty -LiteralPath $path -Name $d.Name -Value $d.OldRaw.Value -PropertyType $d.OldRaw.Kind -Force -ErrorAction Stop | Out-Null }
            "set $($d.Key)\$($d.Name) = $($d.Old)"
        }
    } catch { "FAILED $($d.Key)\$($d.Name): $($_.Exception.Message)" }
}
'Done. Sign out or reboot for notification changes to take effect.'

