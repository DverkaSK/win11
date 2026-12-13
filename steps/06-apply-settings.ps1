# Run on the OLD Windows after 05. Copies user-level Windows settings from the live HKCU into the target's offline
# NTUSER.DAT / UsrClass.dat, rewriting C:\Users\<OldUser> -> C:\Users\<NewUser>:
# theme/accent/wallpaper/cursors, Explorer & taskbar (clock with seconds etc.), mouse/keyboard, env vars,
# autostart of portable programs, custom right-click menus, URL handlers/file associations of copied programs,
# and a consistent snapshot of Throne's SQLite DB.
. "$PSScriptRoot\..\lib\common.ps1"
Assert-Admin
$cfg = Get-WinConfig; $dst = $cfg.NewProfile; $R = $cfg.TargetRoot
$newProf = "C:\Users\$($cfg.NewUser)"
$rx = New-ProfileRegex $cfg.OldUser
$cu = [Microsoft.Win32.Registry]::CurrentUser; $us = [Microsoft.Win32.Registry]::Users

# ---------- NTUSER.DAT ----------
Mount-Hive 'HKU\APPLYNEW' "$dst\NTUSER.DAT"
try {
    function Copy-Reg([string]$rel, [string[]]$names, [string[]]$skip, [switch]$Recurse) {
        $s = $cu.OpenSubKey($rel); if (-not $s) { "  (missing on old) $rel"; return }
        $d = $us.CreateSubKey("APPLYNEW\$rel"); Copy-RegTree $s $d $rx $newProf $names $skip -Recurse:$Recurse; $s.Close(); $d.Close()
    }
    $cv = 'Software\Microsoft\Windows\CurrentVersion'
    Copy-Reg 'Control Panel\Desktop' 'WallPaper', 'WallpaperStyle', 'TileWallpaper', 'UserPreferencesMask'
    Copy-Reg 'Control Panel\Colors' 'Hilight', 'MenuHilight', 'HotTrackingColor'
    Copy-Reg 'Control Panel\Cursors' -Recurse
    Copy-Reg 'Control Panel\Mouse' 'MouseSpeed', 'MouseThreshold1', 'MouseThreshold2', 'MouseSensitivity', 'SmoothMouseXCurve', 'SmoothMouseYCurve', 'DoubleClickSpeed'
    Copy-Reg 'Control Panel\Keyboard' 'PrintScreenKeyForSnippingEnabled', 'KeyboardDelay', 'KeyboardSpeed'
    Copy-Reg 'Control Panel\Accessibility\StickyKeys' 'Flags'
    Copy-Reg 'Control Panel\Accessibility\Keyboard Response' 'Flags'
    Copy-Reg 'Control Panel\Accessibility\ToggleKeys' 'Flags'
    Copy-Reg 'Keyboard Layout' -Recurse
    Copy-Reg "$cv\Explorer\Advanced" -skip 'TaskbarStateLastRun', 'TaskbarDa'   # TaskbarDa is ACL-protected; Win11Debloat -DisableWidgets does it
    Copy-Reg "$cv\Explorer\CabinetState"
    Copy-Reg "$cv\Explorer\HideDesktopIcons" -Recurse
    Copy-Reg "$cv\Explorer\Taskband" 'Favorites', 'FavoritesResolve', 'FavoritesVersion', 'FavoritesChanges'
    Copy-Reg "$cv\Themes" 'CurrentTheme'
    Copy-Reg "$cv\Themes\Personalize"
    Copy-Reg "$cv\Explorer\Accent"
    Copy-Reg 'Software\Microsoft\Windows\DWM'
    Copy-Reg "$cv\Search" 'BingSearchEnabled', 'SearchboxTaskbarMode'
    Copy-Reg "$cv\Policies\Explorer"
    Copy-Reg 'Software\Microsoft\Windows\Shell\Bags\1\Desktop'
    Copy-Reg 'Software\Microsoft\Windows NT\CurrentVersion\Fonts'
    Copy-Reg 'Console' -Recurse
    Copy-Reg 'Software\Policies' -Recurse                                   # user policies: Copilot, AI, Spotlight, search suggestions
    Copy-Reg 'Software\Microsoft\Multimedia\Audio\DeviceCpl'                # sound panel: show disabled/disconnected devices
    Copy-Reg 'Software\Microsoft\TabletTip\1.7'                             # touch keyboard: autocorrect/spellcheck
    Copy-Reg 'Control Panel\International\User Profile' 'HttpAcceptLanguageOptOut'
    Copy-Reg 'Environment' -skip 'TEMP', 'TMP', 'OneDrive'
    # Autostart: only programs that already exist on the target (installers re-create their own entries).
    $run = $cu.OpenSubKey("$cv\Run"); $d = $us.CreateSubKey("APPLYNEW\$cv\Run")
    foreach ($v in $run.GetValueNames()) {
        $cmd = $rx.Replace([string]$run.GetValue($v), $newProf)
        $exe = if ($cmd -match '^"([^"]+)"') { $Matches[1] } else { ($cmd -split ' (?=-|/|--)')[0] }
        if ($exe -like "$newProf\*" -and (Test-Path ($exe -replace '^C:', $R))) { $d.SetValue($v, $cmd, 'String'); "  autostart + $v" }
    }
    $run.Close(); $d.Close()
} finally { Dismount-Hive 'HKU\APPLYNEW' }
'NTUSER.DAT done'

# ---------- UsrClass.dat (HKCU\Software\Classes) ----------
# Programs/scripts inside the old profile that a registry entry depends on.
$exeRx = [regex]('(?i)C:\\Users\\' + [regex]::Escape($cfg.OldUser) + '\\[^"%,]+?\.(exe|ps1)')
$skipTop = 'CLSID', 'Interface', 'TypeLib', 'WOW6432Node', 'Local Settings', 'AppID', 'SystemFileAssociations', '*', 'Directory', 'AllFilesystemObjects',
           'Drive', 'Folder', 'DesktopBackground', 'Applications', 'MIME', 'Extensions', 'ActivatableClasses', 'PackagedCom'
function Get-ExeRefs($k, $depth) { if ($depth -gt 5) { return }
    foreach ($n in $k.GetValueNames()) { $v = $k.GetValue($n, $null, 'DoNotExpandEnvironmentNames'); if ($v -is [string]) { $exeRx.Matches($v) | ForEach-Object Value } }
    foreach ($s in $k.GetSubKeyNames()) { $c = $k.OpenSubKey($s); if ($c) { Get-ExeRefs $c ($depth + 1); $c.Close() } } }
function Test-OnTarget($exe) { Test-Path -LiteralPath ($rx.Replace($exe, $newProf) -replace '^C:', $R) }

Mount-Hive 'HKU\CLSNEW' "$dst\AppData\Local\Microsoft\Windows\UsrClass.dat"
try {
    $old = $cu.OpenSubKey('Software\Classes'); $new = $us.OpenSubKey('CLSNEW', $true)
    # 1. Custom right-click entries (shell verbs) under *, Directory, SystemFileAssociations\<ext|video|...>.
    $verbRoots = @('*\shell', 'Directory\shell', 'Directory\Background\shell', 'AllFilesystemObjects\shell') +
                 @($old.OpenSubKey('SystemFileAssociations').GetSubKeyNames() | ForEach-Object { "SystemFileAssociations\$_\shell" })
    foreach ($vr in $verbRoots) {
        $k = $old.OpenSubKey($vr); if (-not $k) { continue }
        foreach ($verb in $k.GetSubKeyNames()) {
            $vk = $k.OpenSubKey($verb); if (-not $vk) { continue }
            if ($new.OpenSubKey("$vr\$verb")) { $vk.Close(); continue }
            $deps = @(Get-ExeRefs $vk 0)
            if (@($deps | Where-Object { -not (Test-OnTarget $_) }).Count -eq 0) {
                $d = $new.CreateSubKey("$vr\$verb"); Copy-RegTree $vk $d $rx $newProf -Recurse; $d.Close(); "  menu + $vr\$verb"
            } else { "  menu skipped (program not on target): $vr\$verb" }
            $vk.Close()
        }
        $k.Close()
    }
    # 2. ProgIDs / URL protocols of programs that were copied as files (not reinstalled), + their .ext mappings.
    $existing = @{}; foreach ($n in $new.GetSubKeyNames()) { $existing[$n.ToLower()] = 1 }
    $copied = @()
    foreach ($top in $old.GetSubKeyNames()) {
        if ($top -in $skipTop -or $existing[$top.ToLower()] -or $top.StartsWith('.')) { continue }
        $k = $old.OpenSubKey($top); if (-not $k) { continue }
        $refs = @(Get-ExeRefs $k 0)
        if ($refs -and @($refs | Where-Object { -not (Test-OnTarget $_) }).Count -eq 0) { $d = $new.CreateSubKey($top); Copy-RegTree $k $d $rx $newProf -Recurse; $d.Close(); $copied += $top }
        $k.Close()
    }
    $exts = 0
    foreach ($top in $old.GetSubKeyNames() | Where-Object { $_.StartsWith('.') -and -not $existing[$_.ToLower()] }) {
        $k = $old.OpenSubKey($top); if ([string]$k.GetValue('') -in $copied) { $d = $new.CreateSubKey($top); Copy-RegTree $k $d $rx $newProf -Recurse; $d.Close(); $exts++ }; $k.Close()
    }
    "  handlers/ProgIDs: $($copied.Count), extension mappings: $exts"
    $old.Close(); $new.Close()
} finally { Dismount-Hive 'HKU\CLSNEW' }
'UsrClass.dat done'

# ---------- Throne: consistent DB snapshot (the live DB is in WAL mode, a plain copy can be torn) ----------
$throne = "$($cfg.OldProfile)\AppData\Roaming\Throne\config"
if (Test-Path "$throne\throne.db") {
    $py = Get-Command python -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source
    if (-not $py) { $py = Get-ChildItem "$($cfg.OldProfile)\AppData\Local\Programs\Python\*\python.exe" | Select-Object -First 1 -ExpandProperty FullName }
    $snap = Join-Path $env:TEMP 'throne-snapshot.db'; Remove-Item $snap -ErrorAction SilentlyContinue
    $dbUri = ($throne -replace '\\', '/') + '/throne.db'
    & $py -I -c "import sqlite3,sys; s=sqlite3.connect('file:'+sys.argv[1]+'?mode=ro',uri=True); d=sqlite3.connect(sys.argv[2]); s.backup(d); print('throne.db integrity:', d.execute('pragma integrity_check').fetchone()[0]); d.close(); s.close()" $dbUri $snap
    if ($LASTEXITCODE) { throw 'Throne DB snapshot failed' }
    $tdst = "$dst\AppData\Roaming\Throne\config"
    Remove-Item "$tdst\throne.db-wal", "$tdst\throne.db-shm" -ErrorAction SilentlyContinue
    Copy-Item $snap "$tdst\throne.db" -Force; Remove-Item $snap
}
