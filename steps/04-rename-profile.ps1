# Run on the OLD Windows after the new one finished OOBE once (so its profile exists) and you came back.
# Renames the OOBE profile folder on the target to NewUser and rewrites the paths in its offline registry hives,
# then creates a junction C:\Users\<OldUser> -> C:\Users\<NewUser> on the target so old absolute paths keep working.
# The ACCOUNT name itself is renamed by first-boot\setup.ps1 (Rename-LocalUser needs the running system).
param([string]$OobeUser)
. "$PSScriptRoot\..\lib\common.ps1"
Assert-Admin
$cfg = Get-WinConfig; $R = $cfg.TargetRoot; $New = $cfg.NewUser
if (Get-Process robocopy -ErrorAction SilentlyContinue) { throw 'robocopy is running; wait for copies to finish' }

if (-not $OobeUser) {
    $skip = 'Public', 'Default', 'Default User', 'All Users', 'defaultuser0', $cfg.OldUser
    $cand = @(Get-ChildItem "$R\Users" -Directory -Force | Where-Object { $_.Name -notin $skip -and -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -and (Test-Path "$($_.FullName)\NTUSER.DAT") })
    if ($cand.Count -ne 1) { throw "Can't pick the OOBE profile automatically ($($cand.Name -join ', ')); pass -OobeUser" }
    $OobeUser = $cand[0].Name
}
"OOBE profile: $OobeUser -> $New"
$newDir = "$R\Users\$New"

if ($OobeUser -ne $New) {
    $oldDir = "$R\Users\$OobeUser"
    if (Test-Path $newDir) { throw "$newDir already exists" }
    $bk = "$($cfg.WorkDir)\hive-backup"; New-Item -ItemType Directory -Force $bk | Out-Null
    Copy-Item "$R\Windows\System32\config\SOFTWARE" "$bk\SOFTWARE" -Force
    Copy-Item "$oldDir\NTUSER.DAT" "$bk\NTUSER.DAT" -Force
    Copy-Item "$oldDir\AppData\Local\Microsoft\Windows\UsrClass.dat" "$bk\UsrClass.dat" -Force
    Rename-Item $oldDir $New

    $pattern = [regex]::new('(?i)(\\Users\\)' + [regex]::Escape($OobeUser) + '(?=\\|$|;|")')
    $stats = @{ values = 0; denied = 0 }
    function Fix-Key([Microsoft.Win32.RegistryKey]$base, [string]$path) {
        $k = $null
        try { $k = $base.OpenSubKey($path, $true) } catch { try { $k = $base.OpenSubKey($path, $false) } catch { return } }
        if (-not $k) { return }
        foreach ($n in $k.GetValueNames()) {
            $kind = $k.GetValueKind($n); $v = $k.GetValue($n, $null, 'DoNotExpandEnvironmentNames'); $changed = $false
            if ($kind -in 'String', 'ExpandString') { if ($pattern.IsMatch([string]$v)) { $v = $pattern.Replace([string]$v, "`${1}$New"); $changed = $true } }
            elseif ($kind -eq 'MultiString') { $nv = @($v | ForEach-Object { $pattern.Replace($_, "`${1}$New") }); if (($nv -join "`n") -ne (@($v) -join "`n")) { $v = [string[]]$nv; $changed = $true } }
            if ($changed) { try { $k.SetValue($n, $v, $kind); $script:stats.values++ } catch { $script:stats.denied++ } }
        }
        foreach ($s in $k.GetSubKeyNames()) { Fix-Key $base "$path\$s" }
        $k.Close()
    }
    Mount-Hive 'HKLM\RNSOFT' "$R\Windows\System32\config\SOFTWARE"
    Mount-Hive 'HKU\RNUSER' "$newDir\NTUSER.DAT"
    Mount-Hive 'HKU\RNCLS' "$newDir\AppData\Local\Microsoft\Windows\UsrClass.dat"
    try {
        Fix-Key ([Microsoft.Win32.Registry]::LocalMachine) 'RNSOFT'
        Fix-Key ([Microsoft.Win32.Registry]::Users) 'RNUSER'
        Fix-Key ([Microsoft.Win32.Registry]::Users) 'RNCLS'
        $pl = Get-ChildItem 'Registry::HKEY_LOCAL_MACHINE\RNSOFT\Microsoft\Windows NT\CurrentVersion\ProfileList' | ForEach-Object { (Get-ItemProperty $_.PSPath).ProfileImagePath }
        "ProfileList: $($pl -join '; ')"
    } finally { Dismount-Hive 'HKU\RNCLS'; Dismount-Hive 'HKU\RNUSER'; Dismount-Hive 'HKLM\RNSOFT' }
    "rewritten values: $($stats.values), denied writes: $($stats.denied) (should be 0 for values that matched)"
}

if ($cfg.OldUser -ne $New) {
    $j = "$R\Users\$($cfg.OldUser)"
    if (Test-Path $j) { cmd /c rmdir "$j" | Out-Null }
    cmd /c mklink /J "$j" "C:\Users\$New" | Out-Null
    "junction $j -> $((Get-Item $j -Force).Target)"
}
