# First run on the NEW Windows (via RUN-ME.bat, elevated). Reads config.psd1 from the same folder.
#   1 winget installs   2 npm PATH   3 Win11Debloat   4 Wi-Fi, power plan, certificates   last: rename the account to NewUser
$ErrorActionPreference = 'Continue'
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { Write-Host 'Run as administrator (use RUN-ME.bat).' -ForegroundColor Red; return }
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$cfg = Import-PowerShellDataFile (Join-Path $here 'config.psd1')
$local = Join-Path $here 'config.local.psd1'   # machine values on top (same merge as lib\common.ps1)
if (Test-Path $local) { $l = Import-PowerShellDataFile $local; foreach ($k in $l.Keys) { $cfg[$k] = $l[$k] } }

# The account rename runs LAST: right after Rename-LocalUser the running session's name no longer maps to its SID
# (0x80070534), and MSIX installs (the winget source index), WMI and Win11Debloat all fail until the next sign-in.
$log = Join-Path $here 'install-log.csv'
'Id,Result,ExitCode' | Set-Content $log -Encoding UTF8
Write-Host '== 1/4 Installing apps via winget ==' -ForegroundColor Cyan
winget source update --disable-interactivity | Out-Null
$ids = @(Get-Content (Join-Path $here 'apps.txt') | Where-Object { $_.Trim() })
if ($cfg.Claudex) {
    # The standalone Codex bin junction is skipped by robocopy /XJ.
    if ('OpenAI.Codex' -notin $ids -and !(Get-Command codex.exe -ErrorAction SilentlyContinue) -and
        !(Test-Path "$env:LOCALAPPDATA\Programs\OpenAI\Codex\bin\codex.exe")) { $ids += 'OpenAI.Codex' }
    if ('Warp.Warp' -notin $ids) { $ids += 'Warp.Warp' }
}
$i = 0
foreach ($id in $ids) {
    $i++; Write-Host ('[{0}/{1}] {2}' -f $i, $ids.Count, $id)
    # Timeout per package: a download can hang forever (2026-12-13: TeamSpeak via Delivery Optimization sat 10+ min at 0).
    $p = Start-Process winget -ArgumentList "install --id $id -e --silent --accept-package-agreements --accept-source-agreements --disable-interactivity" -NoNewWindow -PassThru
    $null = $p.Handle   # keeps ExitCode readable after exit
    $tmo = if ($cfg.WingetTimeoutMin) { [int]$cfg.WingetTimeoutMin } else { 20 }
    if (-not $p.WaitForExit($tmo * 60000)) { & taskkill /PID $p.Id /T /F | Out-Null; $code = 'timeout' } else { $code = $p.ExitCode }
    $res = switch ($code) { 0 { 'installed' } -1978335189 { 'already-installed' } -1978335212 { 'not-found' } 'timeout' { 'timeout' } default { 'failed' } }
    "$id,$res,$code" | Add-Content $log -Encoding UTF8
}

Write-Host '== 2/4 npm global PATH ==' -ForegroundColor Cyan
$npm = Join-Path $env:APPDATA 'npm'
$userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
if ($userPath -notlike "*$npm*") { [Environment]::SetEnvironmentVariable('Path', ($userPath.TrimEnd(';') + ";$npm"), 'User') }

Write-Host '== 3/4 Win11Debloat ==' -ForegroundColor Cyan
try { & (Join-Path $here 'debloat.ps1') } catch { Write-Host "Win11Debloat FAILED: $_  (rerun debloat.ps1 later; log next to it)" -ForegroundColor Red }
if ($cfg.RemoveOneDrive) {
    Write-Host '== OneDrive ==' -ForegroundColor Cyan
    try { & (Join-Path $here 'remove-onedrive.ps1') } catch { Write-Host "OneDrive removal FAILED: $_" -ForegroundColor Red }
}

Write-Host '== 4/4 Wi-Fi, power plan, certificates ==' -ForegroundColor Cyan
Get-ChildItem (Join-Path $here 'wifi') -Filter *.xml -ErrorAction SilentlyContinue | ForEach-Object { netsh wlan add profile filename="$($_.FullName)" user=all | Out-Null; Write-Host "Wi-Fi: $($_.BaseName)" }
powercfg /setactive SCHEME_MIN; Write-Host 'Power plan: High performance'
if ($cfg.NeverSleep) {   # no sleep, hibernate, monitor-off or disk-off timers (0 = never), mains and battery
    foreach ($t in 'monitor-timeout', 'standby-timeout', 'hibernate-timeout', 'disk-timeout') { foreach ($p in 'ac', 'dc') { powercfg /change "$t-$p" 0 } }
    Write-Host 'Power: never sleep, monitors never turn off'
}
Get-ChildItem (Join-Path $here 'certs') -Filter *.cer -ErrorAction SilentlyContinue | ForEach-Object {
    Import-Certificate -FilePath $_.FullName -CertStoreLocation Cert:\LocalMachine\Root | Out-Null; Write-Host "Root cert: $($_.BaseName)" }
if ($cfg.NoWindowsHello) {   # the password was just set in OOBE, so it is safe to drop the PIN here
    try { & (Join-Path $here 'remove-hello.ps1') } catch { Write-Host "Windows Hello removal FAILED: $_" -ForegroundColor Red }
}
if ($cfg.NoFirewallPrompts) {   # inbound stays blocked as before, only the "allow access?" window is gone
    Set-NetFirewallProfile -All -NotifyOnListen False
}
if ($cfg.NoAutoDnd) {   # clicks through Settings: the rules are not applied from the registry
    try { & (Join-Path $here 'no-auto-dnd.ps1') } catch { Write-Host "Do-not-disturb rules FAILED: $_" -ForegroundColor Red }
}
if ($cfg.DefaultBrowser) {   # after winget: the browser has to be installed and registered
    try { & (Join-Path $here 'default-browser.ps1') } catch { Write-Host "Default browser FAILED: $_" -ForegroundColor Red }
}
if ($cfg.StartupDisabled) {
    try { & (Join-Path $here 'disable-startup.ps1') } catch { Write-Host "Autostart cleanup FAILED: $_" -ForegroundColor Red }
}
if ($cfg.BatteryHubCardOnClick) {
    # Up to 2.x (2.2 here): CardOnClick\<device>=1. Later (2.9): CardOpen\<device>=3 (0 hover card, 1 hover tip, 2 nothing,
    # 3 click); 2.9 migrates CardOnClick=1 itself, so both are written and either version works.
    $bh = 'HKCU:\Software\BatteryHub\Taskbar'
    $keys = @($cfg.BatteryHubCardOnClick) + @(if (Test-Path "$bh\Known") { (Get-Item "$bh\Known").GetValueNames() }) | Select-Object -Unique
    foreach ($pair in @(@('CardOnClick', 1), @('CardOpen', 3))) {
        $sk = "$bh\$($pair[0])"
        if (-not (Test-Path $sk)) { New-Item $sk -Force | Out-Null }   # -Force on an existing key would empty it
        foreach ($k in $keys) { New-ItemProperty $sk -Name $k -PropertyType DWord -Value $pair[1] -Force | Out-Null }
    }
    Write-Host "BatteryHub: card on click for $($keys -join ', ')"
}
if ($cfg.MicApo) {   # before OBS: its scenes look the mic up by name
    try { & (Join-Path $here 'mic-apo.ps1') } catch { Write-Host "Mic setup FAILED: $_" -ForegroundColor Red }
}
if ($cfg.Webcam) {
    try { & (Join-Path $here 'webcam.ps1') } catch { Write-Host "Webcam setup FAILED: $_" -ForegroundColor Red }
}
if ($cfg.ObsScenes) {   # before obs-replay.ps1: both write OBS config, neither touches the other's files
    try { & (Join-Path $here 'obs-scenes.ps1') } catch { Write-Host "OBS scenes FAILED: $_" -ForegroundColor Red }
}
if ($cfg.ObsReplay) {
    try { & (Join-Path $here 'obs-replay.ps1') } catch { Write-Host "OBS replay setup FAILED: $_" -ForegroundColor Red }
}
if ($cfg.Claudex) {
    try { & (Join-Path $here 'claudex\install.ps1') }
    catch { Write-Host "Claudex FAILED: $_  (rerun claudex\install.ps1 later)" -ForegroundColor Red }
}
if ($cfg.CleanDesktop) {
    Write-Host '== Desktop: delete all shortcuts ==' -ForegroundColor Cyan
    try { & (Join-Path $here 'clean-desktop.ps1') | Select-Object -Last 1 } catch { Write-Host "Desktop cleanup FAILED: $_" -ForegroundColor Red }
}

Write-Host "== Account name -> $($cfg.NewUser) ==" -ForegroundColor Cyan
$me = $env:USERNAME
if ($me -ne $cfg.NewUser -and (Get-LocalUser -Name $me -ErrorAction SilentlyContinue)) {
    Rename-LocalUser -Name $me -NewName $cfg.NewUser
    Set-LocalUser -Name $cfg.NewUser -FullName $cfg.NewUser
    Write-Host "Account '$me' renamed to '$($cfg.NewUser)'. Sign out or reboot NOW: until then name->SID lookups fail."
} else { Write-Host 'Account name already right.' }

$r = Import-Csv $log
Write-Host ('Done. Installed: {0}, already: {1}, not found: {2}, failed: {3}, timeout: {4}. Log: {5}' -f `
    @($r | Where-Object Result -eq 'installed').Count, @($r | Where-Object Result -eq 'already-installed').Count, `
    @($r | Where-Object Result -eq 'not-found').Count, @($r | Where-Object Result -eq 'failed').Count, `
    @($r | Where-Object Result -eq 'timeout').Count, $log) -ForegroundColor Green
Write-Host 'Delete the wifi folder here (passwords in clear text), then reboot.'
