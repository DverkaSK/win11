# Put the OBS scene collections and profiles from obs\ (saved by tools\obs-export.ps1) into %APPDATA%\obs-studio,
# with the markers resolved for this system: audio devices by name, monitors by EDID model, the profile path and
# secrets from obs\secrets.psd1 (git-ignored; without it the stream key and widget tokens stay empty).
# Files it replaces are kept as *.before-import.bak. OBS must be closed: it rewrites its config on exit.
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$src = Join-Path $here 'obs'
if (-not (Test-Path $src)) { Write-Host 'OBS scenes: no obs\ folder next to this script, nothing to do.'; return }
if (Get-Process obs64 -ErrorAction SilentlyContinue) { throw 'OBS is running: close it (tray icon -> Exit) and run again.' }
$obs = Join-Path $env:APPDATA 'obs-studio'

$secrets = @{}
if (Test-Path "$src\secrets.psd1") { $secrets = Import-PowerShellDataFile "$src\secrets.psd1" }

# Active audio endpoints: name -> GUID, per direction.
$dev = @{}
foreach ($kind in 'Render', 'Capture') {
    Get-ChildItem "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\$kind" | Where-Object { (Get-ItemProperty $_.PSPath).DeviceState -eq 1 } |
        ForEach-Object {
            # "Mikrofon (fifine Microphone)" as tools\obs-export.ps1 writes it; the short name too, for older exports
            $pr = Get-ItemProperty "$($_.PSPath)\Properties"
            $n = $pr.'{a45c254e-df1c-4efd-8020-67d146a850e0},2'; $if = $pr.'{b3f8fa53-0004-438e-9003-51a46e139bfc},6'
            if ($n -and $if) { $dev["$($kind.ToLower()):$n ($if)"] = $_.PSChildName }
            if ($n -and -not $dev.ContainsKey("$($kind.ToLower()):$n")) { $dev["$($kind.ToLower()):$n"] = $_.PSChildName }
        }
}

# Monitors: EDID model -> interface id (what OBS monitor capture stores).
Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices; using System.Collections.Generic;
public static class ObsMonIds {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct DISPLAY_DEVICE { public int cb;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string DeviceName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceString; public int StateFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceID;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceKey; }
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool EnumDisplayDevices(string dev, uint i, ref DISPLAY_DEVICE dd, uint flags);
    public static List<string> All() {
        var r = new List<string>();
        for (uint i = 0; i < 32; i++) {
            var a = new DISPLAY_DEVICE(); a.cb = Marshal.SizeOf(a);
            if (!EnumDisplayDevices(null, i, ref a, 0)) break;
            for (uint j = 0; j < 8; j++) {
                var m = new DISPLAY_DEVICE(); m.cb = Marshal.SizeOf(m);
                if (!EnumDisplayDevices(a.DeviceName, j, ref m, 1)) break;
                if (!string.IsNullOrEmpty(m.DeviceID)) r.Add(m.DeviceID);
            }
        }
        return r;
    }
}
'@
$mon = @{}
foreach ($id in [ObsMonIds]::All()) { if ($id -match '^\\\\\?\\DISPLAY#([^#]+)#') { $mon[$Matches[1]] = $id } }

$homeBack = $env:USERPROFILE -replace '\\', '\\'
$homeFwd = $env:USERPROFILE -replace '\\', '/'
$warn = New-Object System.Collections.Generic.List[string]

function Resolve-Text([string]$t, [string]$what, [bool]$json) {
    $t = [regex]::Replace($t, '@device:(render|capture):([^@]+)@', {
        param($m)
        $g = $dev["$($m.Groups[1].Value):$($m.Groups[2].Value)"]
        if (-not $g) { $warn.Add("$what : no audio device '$($m.Groups[2].Value)', set to default"); return 'default' }
        '{0.0.' + $(if ($m.Groups[1].Value -eq 'render') { '0' } else { '1' }) + ".00000000}.$g"
    })
    $t = [regex]::Replace($t, '@monitor:([^@]+)@', {
        param($m)
        $id = $mon[$m.Groups[1].Value]
        if (-not $id) { $warn.Add("$what : no monitor $($m.Groups[1].Value) connected, pick it in OBS"); return '' }
        if ($json) { $id -replace '\\', '\\' } else { $id }
    })
    $t = $t.Replace('@home@', $homeBack).Replace('@home/@', $homeFwd)
    $t = [regex]::Replace($t, '@secret:([^@]+)@', {
        param($m)
        $v = $secrets[$m.Groups[1].Value]
        if (-not $v) { $warn.Add("$what : secret '$($m.Groups[1].Value)' missing in obs\secrets.psd1, left empty"); return '' }
        $v
    })
    $t
}

function Install-File([string]$from, [string]$to) {
    $bytes = [IO.File]::ReadAllBytes($from)
    $bom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
    $t = Resolve-Text ([IO.File]::ReadAllText($from)) (Split-Path -Leaf $from) ($from -like '*.json')
    New-Item -ItemType Directory -Force (Split-Path -Parent $to) | Out-Null
    if ((Test-Path $to) -and [IO.File]::ReadAllText($to) -ne $t) { Copy-Item $to "$to.before-import.bak" -Force }
    [IO.File]::WriteAllText($to, $t, (New-Object System.Text.UTF8Encoding $bom))
}

Get-ChildItem "$src\scenes" -Filter *.json -ErrorAction SilentlyContinue | ForEach-Object {
    Install-File $_.FullName (Join-Path $obs "basic\scenes\$($_.Name)")
    Write-Host "OBS scenes: collection $($_.BaseName)"
}
Get-ChildItem "$src\profiles" -Directory -ErrorAction SilentlyContinue | ForEach-Object {
    $p = $_
    Get-ChildItem $p.FullName -File | ForEach-Object { Install-File $_.FullName (Join-Path $obs "basic\profiles\$($p.Name)\$($_.Name)") }
    Write-Host "OBS scenes: profile $($p.Name)"
}
# Browser docks go into user.ini; OBS creates user.ini on first start, so only when it already exists.
$ini = Join-Path $obs 'user.ini'
if ((Test-Path "$src\browser-docks.json") -and (Test-Path $ini)) {
    $docks = Resolve-Text ([IO.File]::ReadAllText("$src\browser-docks.json")) 'browser-docks.json' $true
    $lines = [Collections.Generic.List[string]](Get-Content $ini -Encoding UTF8)
    $i = $lines.FindIndex([Predicate[string]] { param($l) $l -like 'ExtraBrowserDocks=*' })
    if ($i -ge 0) { $lines[$i] = "ExtraBrowserDocks=$docks" }
    else { $b = $lines.IndexOf('[BasicWindow]'); if ($b -lt 0) { $lines.Add('[BasicWindow]'); $b = $lines.Count - 1 }; $lines.Insert($b + 1, "ExtraBrowserDocks=$docks") }
    [IO.File]::WriteAllLines($ini, $lines, (New-Object System.Text.UTF8Encoding $true))
    Write-Host 'OBS scenes: browser docks'
}
# Start menu shortcuts "OBS - <name>" for every collection with a profile of the same name: a second OBS window
# (--multi) next to the replay one in the tray, so streaming or recording there never stops the replay buffer.
# Started with a plain-user token like the replay task (as admin NVENC breaks on 26H2, see obs-replay.ps1).
$obsDir = Join-Path $env:ProgramFiles 'obs-studio\bin\64bit'
$menu = Join-Path ([Environment]::GetFolderPath('Programs')) 'OBS'
$sh = New-Object -ComObject WScript.Shell
# OBS finds --profile / --collection by their names inside (the Stream files are named "Стрим"), not by file name.
Get-ChildItem "$src\scenes" -Filter *.json -ErrorAction SilentlyContinue | Where-Object { Test-Path "$src\profiles\$($_.BaseName)\basic.ini" } | ForEach-Object {
    $coll = ([IO.File]::ReadAllText($_.FullName) | ConvertFrom-Json).name
    $prof = (Get-Content "$src\profiles\$($_.BaseName)\basic.ini" -Encoding UTF8 | Where-Object { $_ -like 'Name=*' } | Select-Object -First 1) -replace '^Name='
    New-Item -ItemType Directory -Force $menu | Out-Null
    $l = $sh.CreateShortcut((Join-Path $menu "OBS - $($_.BaseName).lnk"))
    $l.TargetPath = Join-Path $env:windir 'System32\conhost.exe'
    $l.Arguments = "--headless runas.exe /trustlevel:0x20000 `"\`"$obsDir\obs64.exe\`" --multi --profile \`"$prof\`" --collection \`"$coll\`" --disable-updater`""
    $l.WorkingDirectory = $obsDir; $l.IconLocation = "$obsDir\obs64.exe,0"
    $l.Description = "OBS with the $($_.BaseName) profile and scenes, next to the replay buffer"
    $l.Save()
    Write-Host "OBS scenes: shortcut OBS - $($_.BaseName) in the Start menu"
}
$warn | ForEach-Object { Write-Host $_ -ForegroundColor Yellow }
