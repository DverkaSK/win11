# Turn off autostart entries listed in StartupDisabled (config.psd1) the way Task Manager does: the entry stays,
# and Explorer\StartupApproved\<Run|Run32|StartupFolder> gets a "disabled" value, so it can be turned back on there.
# Names may use wildcards (Edge's is MicrosoftEdgeAutoLaunch_<hash>). setup.ps1 calls it after the installs;
# run it again (elevated) after installing more programs. With -List it only prints all entries and their state.
#
# StartupApproved value: 12 bytes, byte 0 = state (even = enabled, odd = disabled; Task Manager writes 02 / 03),
# bytes 4..11 = FILETIME of the change. A name with no entry yet (Steam and Discord add theirs on first launch)
# is disabled in advance under HKCU: Explorer looks the value up by name, whenever the entry appears.
param([switch]$List)
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$cfg = Import-PowerShellDataFile (Join-Path $here 'config.psd1')
$local = Join-Path $here 'config.local.psd1'
if (Test-Path $local) { $l = Import-PowerShellDataFile $local; foreach ($k in $l.Keys) { $cfg[$k] = $l[$k] } }

$approved = 'Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved'
$sources = @(
    @{ Hive = 'HKCU'; Kind = 'Run'; Key = 'Software\Microsoft\Windows\CurrentVersion\Run' }
    @{ Hive = 'HKCU'; Kind = 'Run32'; Key = 'Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Run' }
    @{ Hive = 'HKLM'; Kind = 'Run'; Key = 'Software\Microsoft\Windows\CurrentVersion\Run' }
    @{ Hive = 'HKLM'; Kind = 'Run32'; Key = 'Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Run' }
    @{ Hive = 'HKCU'; Kind = 'StartupFolder'; Dir = [Environment]::GetFolderPath('Startup') }
    @{ Hive = 'HKLM'; Kind = 'StartupFolder'; Dir = [Environment]::GetFolderPath('CommonStartup') }
)
$entries = foreach ($s in $sources) {
    $names = if ($s.Dir) { Get-ChildItem $s.Dir -File -ErrorAction SilentlyContinue | Where-Object Name -ne 'desktop.ini' | ForEach-Object Name }
             elseif (Test-Path "$($s.Hive):\$($s.Key)") { (Get-Item "$($s.Hive):\$($s.Key)").GetValueNames() | Where-Object { $_ } }
    foreach ($n in $names) { [pscustomobject]@{ Hive = $s.Hive; Kind = $s.Kind; Name = $n } }
}
function Get-State($hive, $kind, $name) {
    $k = "${hive}:\$approved\$kind"
    $v = if (Test-Path $k) { (Get-Item $k).GetValue($name) }
    if ($v -and $v.Count -gt 0 -and ($v[0] -band 1)) { 'off' } else { 'on' }
}

if ($List) {
    $entries | ForEach-Object { $_ | Add-Member State (Get-State $_.Hive $_.Kind $_.Name) -PassThru } |
        Sort-Object State, Name | Format-Table State, Hive, Kind, Name -AutoSize | Out-String
    return
}

$stamp = [BitConverter]::GetBytes((Get-Date).ToFileTime())
$off = [byte[]](@(3, 0, 0, 0) + $stamp)
$done = @()
foreach ($pat in @($cfg.StartupDisabled)) {
    $hits = @($entries | Where-Object Name -like $pat)
    if (-not $hits -and -not [Management.Automation.WildcardPattern]::ContainsWildcardCharacters($pat)) {
        $hits = @([pscustomobject]@{ Hive = 'HKCU'; Kind = $(if ($pat -like '*.lnk') { 'StartupFolder' } else { 'Run' }); Name = $pat })
    }
    foreach ($e in $hits) {
        if ((Get-State $e.Hive $e.Kind $e.Name) -eq 'off') { continue }
        $k = "$($e.Hive):\$approved\$($e.Kind)"
        if (-not (Test-Path $k)) { New-Item $k -Force | Out-Null }
        New-ItemProperty $k -Name $e.Name -PropertyType Binary -Value $off -Force | Out-Null
        $done += "$($e.Hive) $($e.Kind)\$($e.Name)"
    }
}
if ($done) { "Autostart off: $($done -join ', ')" } else { 'Autostart: nothing to turn off' }
