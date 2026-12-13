# Make the NEW (live) Windows' security settings match the OLD system, read from its disk (offline hives).
# Run elevated on the new Windows with the old system partition mounted, e.g. -OldRoot O:
# Covers UAC, SmartScreen, Defender (real-time, cloud/samples, exclusions), Smart App Control, Core isolation (HVCI/VBS),
# LSA protection, firewall profiles, Mark-of-the-Web. Without -Apply it only reports. With -Apply it first exports the
# current keys to <BackupDir> (reg import to roll back). A reboot is needed for UAC/HVCI/VBS/LSA changes.
# 2026-12-13: the old system had UAC fully off (EnableLUA=0); the fresh one prompted on every elevation.
param([Parameter(Mandatory)][string]$OldRoot, [string]$OldUser, [switch]$Apply,
      [string]$BackupDir = (Join-Path $env:USERPROFILE "Documents\security-backup-$(Get-Date -Format yyyyMMdd-HHmm)"))
$ErrorActionPreference = 'Continue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $OldUser) {
    foreach ($d in $here, (Split-Path $here)) { $f = Join-Path $d 'config.local.psd1'; if (Test-Path $f) { $OldUser = (Import-PowerShellDataFile $f).OldUser; break } }
}
if (-not $OldUser) { throw 'Give -OldUser (profile folder name on the old system)' }

# Hive, key (SYSTEM keys relative to the control set), value names
$items = @(
    ,@('SOFTWARE', 'Microsoft\Windows\CurrentVersion\Policies\System', 'EnableLUA', 'ConsentPromptBehaviorAdmin', 'ConsentPromptBehaviorUser',
      'PromptOnSecureDesktop', 'SoftwareSASGeneration', 'FilterAdministratorToken', 'EnableInstallerDetection', 'ValidateAdminCodeSignatures', 'EnableVirtualization')
    ,@('SOFTWARE', 'Microsoft\Windows\CurrentVersion\Explorer', 'SmartScreenEnabled')
    ,@('SOFTWARE', 'Policies\Microsoft\Windows\System', 'EnableSmartScreen', 'ShellSmartScreenLevel')
    ,@('SOFTWARE', 'Policies\Microsoft\Windows Defender', 'DisableAntiSpyware', 'DisableAntiVirus')
    ,@('SOFTWARE', 'Policies\Microsoft\Windows Defender\Real-Time Protection', 'DisableRealtimeMonitoring', 'DisableBehaviorMonitoring', 'DisableOnAccessProtection', 'DisableScanOnRealtimeEnable')
    ,@('SOFTWARE', 'Policies\Microsoft\Windows Defender\Spynet', 'SpynetReporting', 'SubmitSamplesConsent')
    ,@('SOFTWARE', 'Microsoft\Windows\CurrentVersion\Policies\Attachments', 'SaveZoneInformation', 'ScanWithAntiVirus')
    ,@('SYSTEM', 'Control\DeviceGuard', 'EnableVirtualizationBasedSecurity', 'RequirePlatformSecurityFeatures')
    ,@('SYSTEM', 'Control\DeviceGuard\Scenarios\HypervisorEnforcedCodeIntegrity', 'Enabled')
    ,@('SYSTEM', 'Control\Lsa', 'RunAsPPL', 'LsaCfgFlags')
    ,@('SYSTEM', 'Control\CI\Policy', 'VerifiedAndReputablePolicyState')
    ,@('SYSTEM', 'Services\SharedAccess\Parameters\FirewallPolicy\DomainProfile', 'EnableFirewall')
    ,@('SYSTEM', 'Services\SharedAccess\Parameters\FirewallPolicy\StandardProfile', 'EnableFirewall')
    ,@('SYSTEM', 'Services\SharedAccess\Parameters\FirewallPolicy\PublicProfile', 'EnableFirewall')
    ,@('USER', 'Software\Microsoft\Windows\CurrentVersion\AppHost', 'EnableWebContentEvaluation', 'PreventOverride')
    ,@('USER', 'Software\Microsoft\Windows\CurrentVersion\Policies\Attachments', 'SaveZoneInformation', 'ScanWithAntiVirus')
    ,@('USER', 'Software\Microsoft\Edge\SmartScreenEnabled', '(default)')
)
# Defender's own (non-policy) state: tamper-protected, so it is only reported; real-time state is changed via Set-MpPreference.
$defenderInfo = @(
    ,@('SOFTWARE', 'Microsoft\Windows Defender\Real-Time Protection', 'DisableRealtimeMonitoring')
    ,@('SOFTWARE', 'Microsoft\Windows Defender\Features', 'TamperProtection')
    ,@('SOFTWARE', 'Microsoft\Windows Defender\Spynet', 'SpyNetReporting', 'SubmitSamplesConsent')
)

reg load HKLM\SECOLDSOFT "$OldRoot\Windows\System32\config\SOFTWARE" | Out-Null
reg load HKLM\SECOLDSYS "$OldRoot\Windows\System32\config\SYSTEM" | Out-Null
reg load HKU\SECOLDUSER "$OldRoot\Users\$OldUser\NTUSER.DAT" | Out-Null
$cs = 'ControlSet{0:D3}' -f (Get-ItemProperty 'Registry::HKEY_LOCAL_MACHINE\SECOLDSYS\Select').Current
function Get-Path([string]$hive, [string]$key, [bool]$old) {
    switch ($hive) {
        'SOFTWARE' { if ($old) { "Registry::HKEY_LOCAL_MACHINE\SECOLDSOFT\$key" } else { "Registry::HKEY_LOCAL_MACHINE\SOFTWARE\$key" } }
        'SYSTEM' { if ($old) { "Registry::HKEY_LOCAL_MACHINE\SECOLDSYS\$cs\$key" } else { "Registry::HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\$key" } }
        'USER' { if ($old) { "Registry::HKEY_USERS\SECOLDUSER\$key" } else { "Registry::HKEY_CURRENT_USER\$key" } }
    }
}
function Read-Val([string]$path, [string]$name) {
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    $k = Get-Item -LiteralPath $path
    $n = if ($name -eq '(default)') { '' } else { $name }
    if ($k.GetValueNames() -notcontains $n) { return $null }
    [pscustomobject]@{ Value = $k.GetValue($n, $null, 'DoNotExpandEnvironmentNames'); Kind = $k.GetValueKind($n) }
}
function Show($v) { if ($null -eq $v) { '<absent>' } else { [string]$v.Value } }

$rows = @(); $exclOld = @{}
try {
    foreach ($it in $items) {
        $hive, $key = $it[0], $it[1]
        foreach ($name in $it[2..($it.Count - 1)]) {
            $o = Read-Val (Get-Path $hive $key $true) $name; $n = Read-Val (Get-Path $hive $key $false) $name
            $rows += [pscustomobject]@{ Hive = $hive; Key = $key; Name = $name; Old = (Show $o); New = (Show $n); OldRaw = $o; Differs = ((Show $o) -ne (Show $n)) }
        }
    }
    $defOldSamples = (Read-Val (Get-Path 'SOFTWARE' 'Microsoft\Windows Defender\Spynet' $true) 'SubmitSamplesConsent').Value
    $defOldTamper = (Read-Val (Get-Path 'SOFTWARE' 'Microsoft\Windows Defender\Features' $true) 'TamperProtection').Value
    $defNewTamper = (Read-Val (Get-Path 'SOFTWARE' 'Microsoft\Windows Defender\Features' $false) 'TamperProtection').Value
    "--- Defender state (report only)"
    foreach ($it in $defenderInfo) { foreach ($name in $it[2..($it.Count - 1)]) {
        "{0}\{1}: old={2} new={3}" -f $it[1], $name, (Show (Read-Val (Get-Path $it[0] $it[1] $true) $name)), (Show (Read-Val (Get-Path $it[0] $it[1] $false) $name)) } }
    foreach ($t in 'Paths', 'Processes', 'Extensions', 'IpAddresses') {
        $p = "Registry::HKEY_LOCAL_MACHINE\SECOLDSOFT\Microsoft\Windows Defender\Exclusions\$t"
        # The old profile path (C:\Users\<OldUser>) is mapped to this profile, so exclusions follow the renamed user.
        $exclOld[$t] = if (Test-Path -LiteralPath $p) { @((Get-Item -LiteralPath $p).GetValueNames() | Where-Object { $_ } | ForEach-Object { $_ -replace ('^C:\\Users\\' + [regex]::Escape($OldUser) + '(?=\\|$)'), $env:USERPROFILE.Replace('$', '$$') }) } else { @() }
    }
} finally {
    [gc]::Collect(); [gc]::WaitForPendingFinalizers(); Start-Sleep 1
    foreach ($h in 'HKU\SECOLDUSER', 'HKLM\SECOLDSYS', 'HKLM\SECOLDSOFT') { reg unload $h 2>$null | Out-Null; if ($LASTEXITCODE) { Start-Sleep 2; [gc]::Collect(); reg unload $h | Out-Null } }
}
$mp = Get-MpPreference
$exclNew = @{ Paths = @($mp.ExclusionPath); Processes = @($mp.ExclusionProcess); Extensions = @($mp.ExclusionExtension); IpAddresses = @($mp.ExclusionIpAddress) }
"--- Defender exclusions on the old system"
foreach ($t in $exclOld.Keys) { foreach ($x in $exclOld[$t]) { "{0,-11} {1}{2}" -f $t, $x, $(if ($exclNew[$t] -contains $x) { '' } else { '   <- missing here' }) } }
"--- Differences"
$rows | Where-Object Differs | Format-Table Hive, Key, Name, Old, New -AutoSize | Out-String -Width 220

if (-not $Apply) { 'Report only. Rerun with -Apply to make the new system match.'; return }

New-Item -ItemType Directory -Force $BackupDir | Out-Null
foreach ($r in ($rows | Where-Object Differs | Select-Object -Unique Hive, Key)) {
    $live = (Get-Path $r.Hive $r.Key $false) -replace '^Registry::', ''
    $file = Join-Path $BackupDir ((($r.Hive + '_' + $r.Key) -replace '[\\ ]', '_') + '.reg')
    if (Test-Path -LiteralPath "Registry::$live") { reg export $live $file /y | Out-Null }
}
"backup of changed keys: $BackupDir"
foreach ($r in ($rows | Where-Object Differs)) {
    $path = Get-Path $r.Hive $r.Key $false
    $n = if ($r.Name -eq '(default)') { '' } else { $r.Name }
    try {
        # For these, "absent" on the old system meant OFF, but a fresh install may turn them on by default when absent: write 0.
        $absentMeansOff = 'VerifiedAndReputablePolicyState', 'Enabled', 'RunAsPPL', 'LsaCfgFlags', 'EnableVirtualizationBasedSecurity'
        if ($null -eq $r.OldRaw -and $r.Name -in $absentMeansOff) {
            New-ItemProperty -LiteralPath $path -Name $n -Value 0 -PropertyType DWord -Force -ErrorAction Stop | Out-Null; "set $($r.Key)\$($r.Name) = 0 (absent on old = off)"
        }
        elseif ($null -eq $r.OldRaw) { Remove-ItemProperty -LiteralPath $path -Name $n -ErrorAction Stop; "removed $($r.Key)\$($r.Name)" }
        else {
            if (-not (Test-Path -LiteralPath $path)) { New-Item -Path $path -Force | Out-Null }
            if ($n -eq '') {   # New-ItemProperty cannot write a key's default value; reg.exe can (with its type)
                $t = @{ DWord = 'REG_DWORD'; String = 'REG_SZ'; ExpandString = 'REG_EXPAND_SZ'; QWord = 'REG_QWORD' }[[string]$r.OldRaw.Kind]
                reg add ($path -replace '^Registry::', '') /ve /t $t /d $r.OldRaw.Value /f | Out-Null; if ($LASTEXITCODE) { throw "reg add exit $LASTEXITCODE" }
            } else { New-ItemProperty -LiteralPath $path -Name $n -Value $r.OldRaw.Value -PropertyType $r.OldRaw.Kind -Force -ErrorAction Stop | Out-Null }
            "set $($r.Key)\$($r.Name) = $($r.Old)"
        }
    } catch { "FAILED $($r.Key)\$($r.Name): $($_.Exception.Message)" }
}
# Defender's sample-submission choice (its own setting, not the policy): 0 always prompt, 1 send safe, 2 never, 3 send all
if ($null -ne $defOldSamples -and [int]$defOldSamples -ne [int]$mp.SubmitSamplesConsent) {
    try { Set-MpPreference -SubmitSamplesConsent ([int]$defOldSamples) -ErrorAction Stop; "set Defender SubmitSamplesConsent = $defOldSamples" }
    catch { "FAILED Defender SubmitSamplesConsent (Tamper Protection?): $($_.Exception.Message)" }
}
if ($defOldTamper -in 0, 4 -and $defNewTamper -in 1, 5) { 'NOTE: Tamper Protection was OFF on the old system. Windows only lets you turn it off by hand: Windows Security > Virus & threat protection > Manage settings.' }
foreach ($t in $exclOld.Keys) {
    $miss = @($exclOld[$t] | Where-Object { $exclNew[$t] -notcontains $_ }); if (-not $miss) { continue }
    try {
        switch ($t) { 'Paths' { Add-MpPreference -ExclusionPath $miss } 'Processes' { Add-MpPreference -ExclusionProcess $miss }
                      'Extensions' { Add-MpPreference -ExclusionExtension $miss } 'IpAddresses' { Add-MpPreference -ExclusionIpAddress $miss } }
        "added Defender exclusions ($t): $($miss -join '; ')"
    } catch { "FAILED Defender exclusions ($t): $($_.Exception.Message)" }
}
'Done. Reboot for UAC / Core isolation / LSA changes to take effect.'



