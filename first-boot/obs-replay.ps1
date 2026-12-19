# OBS replay buffer, like ShadowPlay's Instant Replay: OBS sits in the tray and keeps the last N minutes of the
# main monitor with PC sound and the microphone in memory; a hotkey saves them to a file.
# Creates a separate OBS profile and scene collection "Replay" (other profiles and collections are left alone)
# and a logon task that starts OBS in the tray with the buffer already running. Settings: ObsReplay in config.psd1.
# OBS must be closed (it rewrites its config on exit); rerun after changing the config or the monitors.
#
# Audio: one track with everything. SeparateTracks = $true adds track 2 = PC sound only and 3 = microphone only, but
# simple tools then pick one of them: the Windows trim (Photos / Media Player) kept only the mic track.
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$cfg = Import-PowerShellDataFile (Join-Path $here 'config.psd1')
$local = Join-Path $here 'config.local.psd1'
if (Test-Path $local) { $l = Import-PowerShellDataFile $local; foreach ($k in $l.Keys) { $cfg[$k] = $l[$k] } }
$rp = $cfg.ObsReplay
if (-not $rp) { Write-Host 'ObsReplay is not set in config.psd1, nothing to do.'; return }

$obsDir = Join-Path $env:ProgramFiles 'obs-studio\bin\64bit'
$obs = Join-Path $obsDir 'obs64.exe'
if (-not (Test-Path $obs)) { throw "OBS is not installed ($obs); install OBSProject.OBSStudio first." }
if (Get-Process obs64 -ErrorAction SilentlyContinue) { throw 'OBS is running: close it (tray icon -> Exit) and run again.' }

$name = 'Replay'
$seconds = [int]($rp.Minutes * 60)
$folder = Join-Path $env:USERPROFILE $rp.Folder
New-Item -ItemType Directory -Force $folder | Out-Null

# Primary monitor: interface id (what OBS monitor capture stores) and the physical resolution.
Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices;
public static class ObsMon {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct DISPLAY_DEVICE { public int cb;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string DeviceName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceString; public int StateFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceID;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceKey; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct DEVMODE {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmDeviceName;
        public short dmSpecVersion, dmDriverVersion, dmSize, dmDriverExtra; public int dmFields;
        public int dmPositionX, dmPositionY, dmDisplayOrientation, dmDisplayFixedOutput;
        public short dmColor, dmDuplex, dmYResolution, dmTTOption, dmCollate;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmFormName;
        public short dmLogPixels; public int dmBitsPerPel, dmPelsWidth, dmPelsHeight, dmDisplayFlags, dmDisplayFrequency;
        public int dmICMMethod, dmICMIntent, dmMediaType, dmDitherType, dmReserved1, dmReserved2, dmPanningWidth, dmPanningHeight; }
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool EnumDisplayDevices(string dev, uint i, ref DISPLAY_DEVICE dd, uint flags);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool EnumDisplaySettings(string dev, int mode, ref DEVMODE dm);
    public static string[] Primary() {
        for (uint i = 0; i < 32; i++) {
            var a = new DISPLAY_DEVICE(); a.cb = Marshal.SizeOf(a);
            if (!EnumDisplayDevices(null, i, ref a, 0)) break;
            if ((a.StateFlags & 4) == 0) continue;                 // DISPLAY_DEVICE_PRIMARY_DEVICE
            var m = new DISPLAY_DEVICE(); m.cb = Marshal.SizeOf(m);
            EnumDisplayDevices(a.DeviceName, 0, ref m, 1);         // EDD_GET_DEVICE_INTERFACE_NAME
            var d = new DEVMODE(); d.dmSize = (short)Marshal.SizeOf(d);
            EnumDisplaySettings(a.DeviceName, -1, ref d);          // ENUM_CURRENT_SETTINGS
            return new[] { m.DeviceID, d.dmPelsWidth.ToString(), d.dmPelsHeight.ToString() };
        }
        return null;
    }
}
'@
$mon = [ObsMon]::Primary()
if (-not $mon -or -not $mon[0]) { throw 'Primary monitor not found.' }
$monId, $w, $h = $mon[0], [int]$mon[1], [int]$mon[2]
Write-Host "OBS replay: primary monitor ${w}x$h, $($rp.Minutes) min, $($rp.Hotkey) -> $folder"

# Encoder: NVENC on NVIDIA, otherwise x264 (CPU) as a fallback.
$nvidia = Get-CimInstance Win32_VideoController | Where-Object Name -match 'NVIDIA'
$enc = if ($nvidia) { 'obs_nvenc_h264_tex' } else { 'obs_x264' }
$encSettings = if ($nvidia) {
    [ordered]@{ rate_control = 'VBR'; bitrate = $rp.Kbps; max_bitrate = [int]($rp.Kbps * 1.5); keyint_sec = 2
                preset2 = 'p5'; tune = 'hq'; multipass = 'qres'; profile = 'high'; bf = 2 }
} else { [ordered]@{ rate_control = 'VBR'; bitrate = $rp.Kbps; keyint_sec = 2; preset = 'veryfast'; profile = 'high' } }

# Hotkey 'Alt+F10' -> {"alt":true,"key":"OBS_KEY_F10"}
$bind = [ordered]@{}
foreach ($part in $rp.Hotkey -split '\+') {
    switch ($part.Trim().ToLower()) {
        'alt' { $bind.alt = $true } 'shift' { $bind.shift = $true }
        { $_ -in 'ctrl', 'control' } { $bind.control = $true } 'win' { $bind.command = $true }
        default { $bind.key = 'OBS_KEY_' + $part.Trim().ToUpper() }
    }
}
$hotkey = @{ bindings = @($bind) } | ConvertTo-Json -Compress -Depth 4

$root = Join-Path $env:APPDATA 'obs-studio\basic'
$prof = Join-Path $root "profiles\$name"
New-Item -ItemType Directory -Force $prof, (Join-Path $root 'scenes') | Out-Null
$utf8 = New-Object System.Text.UTF8Encoding $true   # OBS writes its ini files with a BOM

$ini = @"
[General]
Name=$name

[Output]
Mode=Advanced
FilenameFormatting=%CCYY-%MM-%DD %hh-%mm-%ss

[AdvOut]
Encoder=$enc
RecType=Standard
RecFilePath=$($folder -replace '\\', '/')
RecFormat2=hybrid_mp4
RecEncoder=$enc
RecAudioEncoder=ffmpeg_aac
AudioEncoder=ffmpeg_aac
RecUseRescale=false
RecTracks=$(if ($rp.SeparateTracks) { 7 } else { 1 })
Track1Bitrate=192
Track2Bitrate=192
Track3Bitrate=160
Track1Name=Всё
Track2Name=Звук ПК
Track3Name=Микрофон
RecRB=true
RecRBTime=$seconds
RecRBSize=$([int]([math]::Ceiling($rp.Kbps * 1.5 * $seconds / 8 / 1000 * 1.2)))
RecRBPrefix=Replay
RecRBSuffix=

[Video]
BaseCX=$w
BaseCY=$h
OutputCX=$w
OutputCY=$h
FPSType=0
FPSCommon=$($rp.Fps)
ScaleType=bicubic
ColorFormat=NV12
ColorSpace=709
ColorRange=Partial

[Audio]
SampleRate=48000
ChannelSetup=Stereo

[Hotkeys]
OBSBasic.SaveReplayBuffer=$hotkey
"@
[IO.File]::WriteAllText((Join-Path $prof 'basic.ini'), $ini, $utf8)
[IO.File]::WriteAllText((Join-Path $prof 'recordEncoder.json'), ($encSettings | ConvertTo-Json -Compress), $utf8)

# Scene collection: one scene, the primary monitor fitted to the canvas. Mixers are track bitmasks.
$scr = [guid]::NewGuid().ToString(); $sc = [guid]::NewGuid().ToString()
$collection = [ordered]@{
    name = $name; current_scene = 'Экран'; current_program_scene = 'Экран'; scene_order = @(@{ name = 'Экран' })
    sources = @(
        [ordered]@{ name = 'Экран'; uuid = $sc; id = 'scene'; versioned_id = 'scene'; mixers = 0
                    settings = [ordered]@{ id_counter = 1; custom_size = $false; items = @([ordered]@{
                        name = 'Основной монитор'; source_uuid = $scr; id = 1; visible = $true; locked = $true
                        pos = @{ x = 0.0; y = 0.0 }; scale = @{ x = 1.0; y = 1.0 }; rot = 0.0; align = 5
                        bounds_type = 2; bounds_align = 0; bounds = @{ x = [double]$w; y = [double]$h } }) } }
        [ordered]@{ name = 'Основной монитор'; uuid = $scr; id = 'monitor_capture'; versioned_id = 'monitor_capture'; mixers = 0
                    settings = [ordered]@{ monitor_id = $monId; capture_cursor = $true } }
    )
    DesktopAudioDevice1 = [ordered]@{ name = 'Звук ПК'; uuid = [guid]::NewGuid().ToString(); id = 'wasapi_output_capture'
                                      versioned_id = 'wasapi_output_capture'; settings = @{ device_id = 'default' }; mixers = 3 }  # tracks 1+2
    AuxAudioDevice1     = [ordered]@{ name = 'Микрофон'; uuid = [guid]::NewGuid().ToString(); id = 'wasapi_input_capture'
                                      versioned_id = 'wasapi_input_capture'; settings = @{ device_id = 'default' }; mixers = 5 }   # tracks 1+3
    groups = @(); quick_transitions = @(); saved_projectors = @(); modules = @{}
}
# ExtraSound: more output devices next to the default one, by name. SteelSeries Sonar splits sound into Gaming / Chat /
# Media / Aux devices and the default one is only Gaming, so without this Discord and music would be missing.
$render = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\Render'
$n = 1
foreach ($dev in @($rp.ExtraSound)) {
    if (-not $dev) { continue }
    $ep = Get-ChildItem $render | Where-Object { (Get-ItemProperty $_.PSPath).DeviceState -eq 1 -and
        (Get-ItemProperty "$($_.PSPath)\Properties").'{a45c254e-df1c-4efd-8020-67d146a850e0},2' -eq $dev } | Select-Object -First 1
    if (-not $ep) { Write-Host "OBS replay: no active output device '$dev', skipped" -ForegroundColor Yellow; continue }
    $u = [guid]::NewGuid().ToString(); $n++
    $collection.sources += [ordered]@{ name = $dev; uuid = $u; id = 'wasapi_output_capture'; versioned_id = 'wasapi_output_capture'
                                       settings = @{ device_id = "{0.0.0.00000000}.$($ep.PSChildName)" }; mixers = 3 }
    $collection.sources[0].settings.items += [ordered]@{ name = $dev; source_uuid = $u; id = $n; visible = $true; locked = $true
                                                         pos = @{ x = 0.0; y = 0.0 }; scale = @{ x = 1.0; y = 1.0 }; rot = 0.0; align = 5 }
    $collection.sources[0].settings.id_counter = $n
    Write-Host "OBS replay: + $dev"
}
# SaveSound: an OBS Lua script plays it when the replay is saved (silence after the hotkey = nothing was saved).
# Plain file name = one from C:\Windows\Media. PlaySound goes to the default output device, so the next replay hears it.
if ($rp.SaveSound) {
    $wav = if ([IO.Path]::IsPathRooted($rp.SaveSound)) { $rp.SaveSound } else { Join-Path $env:windir "Media\$($rp.SaveSound)" }
    if (-not (Test-Path $wav)) { Write-Host "OBS replay: no sound file $wav" -ForegroundColor Yellow }
    $lua = Join-Path $env:APPDATA 'obs-studio\replay-saved-sound.lua'
    $luaText = @"
-- Written by obs-replay.ps1 (win11 repo): plays a sound when the replay buffer has been saved.
local obs = obslua
local ffi = require("ffi")
ffi.cdef[[
int PlaySoundW(const wchar_t *sound, void *hmod, unsigned int flags);
int MultiByteToWideChar(unsigned int cp, unsigned long flags, const char *src, int srclen, wchar_t *dst, int dstlen);
]]
local winmm = ffi.load("winmm")
local function wide(s)   -- UTF-8 -> UTF-16 for PlaySoundW (the path may be non-ASCII)
    local buf = ffi.new("wchar_t[?]", #s + 1)
    ffi.C.MultiByteToWideChar(65001, 0, s, -1, buf, #s + 1)
    return buf
end
local SOUND = wide([[$wav]])

local function on_event(e)
    if e == obs.OBS_FRONTEND_EVENT_REPLAY_BUFFER_SAVED then
        winmm.PlaySoundW(SOUND, nil, 0x00020003)   -- SND_FILENAME | SND_NODEFAULT | SND_ASYNC
        obs.script_log(obs.LOG_INFO, "replay saved, sound played")
    end
end

function script_description() return "Sound when the replay buffer is saved" end
function script_load(settings) obs.obs_frontend_add_event_callback(on_event) end
"@
    [IO.File]::WriteAllText($lua, ($luaText -replace "`r`n", "`n"), (New-Object System.Text.UTF8Encoding $false))   # Lua chokes on a BOM
    $collection.modules = @{ 'scripts-tool' = @(@{ path = ($lua -replace '\\', '/'); settings = @{} }) }
}
[IO.File]::WriteAllText((Join-Path $root "scenes\$name.json"), ($collection | ConvertTo-Json -Depth 10), $utf8)

# Logon task: start OBS in the tray on the Replay profile with the buffer running. The .sentinel folder is cleared
# first: after a hard power-off OBS would otherwise stop at the "run in safe mode?" question and never reach the tray.
$sentinel = Join-Path $env:APPDATA 'obs-studio\.sentinel'
$me = [Security.Principal.WindowsIdentity]::GetCurrent().Name   # the task API refuses a bare SID
$actions = @(
    New-ScheduledTaskAction -Execute 'conhost.exe' -Argument "--headless cmd.exe /c rd /s /q `"$sentinel`""
    # OBS started as admin raises its GPU scheduling priority, and on 26H2 / driver 616.92 that breaks NVENC
    # ("NVENC not supported", nvlddmkm event 153; with UAC off every process is admin). runas /trustlevel:0x20000
    # starts it with a plain-user token; monitor capture does not need admin.
    New-ScheduledTaskAction -Execute 'conhost.exe' -WorkingDirectory $obsDir -Argument ("--headless runas.exe /trustlevel:0x20000 " +
        "`"\`"$obs\`" --profile $name --collection $name --startreplaybuffer --minimize-to-tray --disable-missing-files-check --disable-updater`"")
)
$trigger = New-ScheduledTaskTrigger -AtLogOn   # any logon; the task itself runs only as $me
$trigger.Delay = 'PT15S'   # let the audio devices come up first
$principal = New-ScheduledTaskPrincipal -UserId $me -LogonType Interactive -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskName 'OBS Replay' -Action $actions -Trigger $trigger -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
Write-Host "OBS replay: profile and scene collection '$name' written, logon task 'OBS Replay' registered."
