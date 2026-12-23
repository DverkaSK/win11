# Microphone processing without SteelSeries GG / Sonar: Equalizer APO (GPLv2) on the mic endpoint with one own plugin,
# Voice (tools\voice): neural noise suppression, tone, auto level, compressor, limiter. Settings: mic-apo.txt.
# Does what Equalizer APO's Device Selector does when the device is ticked, without its window, then sets the mic's
# own level and the default devices. Settings: MicApo in config.psd1. Rerun after replacing the mic.
#
# Windows makes every newly seen mic the default one, and a USB device in another port is a new device: the webcam
# took over Telegram that way, and the AM8 in another port would come up without Equalizer APO. So the script also
# copies itself to %ProgramData%\win11\mic and registers the task "Mic guard": on each new device (event 400 of
# Kernel-PnP/Configuration) it runs with -Guard, which turns off the DisableMics mics, gives a new AM8 endpoint the
# effect and the level, and makes the AM8 the default mic again. Nothing is downloaded in that mode.
#
# The plugin's built copy is in first-boot\vst. What it needs is downloaded and checked against SHA-256: ONNX Runtime
# (Microsoft, MIT) and the models DPDFNet2 48 kHz (Ceva, Apache-2.0) and OpenNC v1 (Apache-2.0).
param([switch]$Guard)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$cfg = Import-PowerShellDataFile (Join-Path $here 'config.psd1')
$local = Join-Path $here 'config.local.psd1'
if (Test-Path $local) { $l = Import-PowerShellDataFile $local; foreach ($k in $l.Keys) { $cfg[$k] = $l[$k] } }
$mc = $cfg.MicApo
if (-not $mc) { Write-Host 'MicApo is not set in config.psd1, nothing to do.'; return }

$apo = Join-Path $env:ProgramFiles 'EqualizerAPO'
$tmp = Join-Path $env:TEMP 'mic-apo'
New-Item -ItemType Directory -Force $tmp | Out-Null
function Get-File($url, $file) {
    $out = Join-Path $tmp $file
    if (-not (Test-Path $out)) { curl.exe -sSLf -o $out $url; if ($LASTEXITCODE) { throw "download failed: $url" } }
    if ((Get-Item $out).Length -lt 10KB) { Remove-Item $out; throw "download is not a file (blocked or moved?): $url" }
    $out
}

if (-not $Guard) {
    # 1. Equalizer APO. SourceForge serves the file only without a browser User-Agent.
    if (-not (Test-Path "$apo\EqualizerAPO.dll")) {
        Write-Host 'Mic: installing Equalizer APO'
        $setup = Get-File "https://sourceforge.net/projects/equalizerapo/files/$($mc.ApoVersion)/EqualizerAPO-x64-$($mc.ApoVersion).exe/download" 'apo-setup.exe'
        Start-Process $setup '/S' -Wait
        Start-Sleep 3
        Get-Process DeviceSelector -ErrorAction SilentlyContinue | Stop-Process -Force   # the installer opens it; done below
    }

    # 2. The Voice plugin into EqualizerAPO\VSTPlugins, its runtime and models into VSTPlugins\voice.
    $vst = Join-Path $apo 'VSTPlugins'
    $vdir = Join-Path $vst 'voice'
    New-Item -ItemType Directory -Force $vdir | Out-Null
    $parts = @(
        @{ File = 'onnxruntime.dll'; Inner = 'onnxruntime-win-x64-1.32.0\lib\onnxruntime.dll'
           Url = 'https://github.com/microsoft/onnxruntime/releases/download/v1.32.0/onnxruntime-win-x64-1.32.0.zip'
           Sha256 = '348c3d29d6995eee37e3451825eaddb7ea7400be3afda6ca2286b12bc775f042' }
        @{ File = 'dpdfnet2.onnx'
           Url = 'https://huggingface.co/Ceva-IP/DPDFNet/resolve/main/onnx/dpdfnet2_48khz_hr.onnx'
           Sha256 = '7f0575a5cec0ba4ffd8f8bd657e06d007e4ccdd955d76faab922b9d3291dc14b' }
        @{ File = 'opennc.onnx'; Inner = 'dfn_stream.onnx'
           Url = 'https://github.com/MAkcanca/OpenNC/releases/download/v1/opennc-v1-stream.zip'
           Sha256 = '14590e7ebc1da72d38646b0796853667ae3e31228b3a2278736b5ed30884ee05' }
    )
    foreach ($p in $parts) {   # Sha256 is that of the file itself, also when it comes in a zip
        $dst = Join-Path $vdir $p.File
        if ((Test-Path $dst) -and (Get-FileHash $dst).Hash -eq $p.Sha256) { continue }
        $src = Get-File $p.Url "voice-$($p.File)$(if ($p.Inner) { '.zip' })"
        if ($p.Inner) {
            $x = Join-Path $tmp "voice-$($p.File)-x"
            Expand-Archive $src $x -Force
            $src = Join-Path $x $p.Inner
        }
        if ((Get-FileHash $src).Hash -ne $p.Sha256) { throw "checksum mismatch: $($p.Url)" }
        Copy-Item $src $dst -Force
        Write-Host "Mic: + voice\$($p.File)"
    }
    # A loaded DLL cannot be overwritten but can be renamed; the audio service restarted below picks up the new one.
    $own = Join-Path $here 'vst\Voice.dll'; $dst = Join-Path $vst 'Voice.dll'
    Get-ChildItem $vst -Filter 'Voice.dll.old*' | Remove-Item -ErrorAction SilentlyContinue
    if (-not (Test-Path $dst) -or (Get-FileHash $own).Hash -ne (Get-FileHash $dst).Hash) {
        try { Copy-Item $own $dst -Force -ErrorAction Stop }
        catch { Rename-Item $dst "Voice.dll.old$(Get-Date -Format yyyyMMddHHmmss)"; Copy-Item $own $dst }
        Write-Host 'Mic: + Voice.dll'
    }
}

# 3. Endpoints by name, "Микрофон (fifine Microphone)": description + interface name.
$mm = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio'
function Get-Endpoints($kind) {
    foreach ($k in Get-ChildItem "$mm\$kind") {
        $pr = Get-ItemProperty "$($k.PSPath)\Properties"
        [pscustomobject]@{ Key = $k; Guid = $k.PSChildName; State = (Get-ItemProperty $k.PSPath).DeviceState
                           Name = "$($pr.'{a45c254e-df1c-4efd-8020-67d146a850e0},2') ($($pr.'{b3f8fa53-0004-438e-9003-51a46e139bfc},6'))" }
    }
}
$ep = Get-Endpoints Capture | Where-Object { $_.State -eq 1 -and $_.Name -like "*$($mc.Device)*" } | Select-Object -First 1
if (-not $ep) {
    if ($Guard) { return }
    throw "no active microphone matching '$($mc.Device)' (is it plugged in?)"
}
Write-Host "Mic: $($ep.Name)"

# 4. What Device Selector writes for a capture device: Equalizer APO as the stream effect (SFX), and an empty
#    "Child APOs" entry (the device had no effects of its own to chain).
#    The key is opened for SetValue only: that is all Administrators have (Set-ItemProperty asks for more and is refused).
$apoGuid = '{EACD2258-FCAC-4FF4-B36D-419E924A6D79}'
$sfx = '{d04e05a6-594b-4fb6-a80d-01af5eed7d1d}'
$fxPath = "SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\Capture\$($ep.Guid)\FxProperties"
$fx = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($fxPath, [Microsoft.Win32.RegistryKeyPermissionCheck]::ReadWriteSubTree,
    [Security.AccessControl.RegistryRights] 'SetValue, QueryValues')
if (-not $fx) { throw "no FxProperties key for $($ep.Name)" }
$old = $fx.GetValue("$sfx,5")
$newEndpoint = $old -ne $apoGuid   # never had Equalizer APO: a fresh endpoint (another USB port) or the first run
if ($old -and $newEndpoint) {
    Write-Host "Mic: the device has its own effect $old; it is replaced (Device Selector would chain it)" -ForegroundColor Yellow
}
$fx.SetValue("$sfx,5", $apoGuid, 'String')
$fx.SetValue('{d3993a3f-99c2-4402-b5ec-a92a0367664b},5', [string[]]@('{C18E2F7E-933D-4965-B7D1-1EEF228D2AF3}'), 'MultiString')
$fx.Close()
$child = "HKLM:\SOFTWARE\EqualizerAPO\Child APOs\$($ep.Guid)"
New-Item $child -Force | Out-Null
foreach ($i in 1, 2, 5, 6, 7) { Set-ItemProperty $child "$sfx,$i" '!VALUE' }
Set-ItemProperty $child PreMixChild ''; Set-ItemProperty $child PostMixChild ''
Set-ItemProperty $child AllowSilentBufferModification 'false'; Set-ItemProperty $child Version '2'

# 5. config.txt: only this device is processed (the Device: pattern is matched against its name, so a new endpoint
#    of the same mic needs no change here).
if (-not $Guard) {
    $chain = Get-Content (Join-Path $here $mc.Chain) -Raw -Encoding UTF8
    $conf = Join-Path $apo 'config\config.txt'
    if ((Test-Path $conf) -and -not (Test-Path "$conf.default")) { Copy-Item $conf "$conf.default" }
    [IO.File]::WriteAllText($conf, "# written by first-boot\mic-apo.ps1 from $($mc.Chain)`r`nDevice: $($mc.Device)`r`n$chain",
        (New-Object Text.UTF8Encoding $true))
}

# 6. The mic's own level (applied inside the device, before USB: cleaner than gain in software), default devices,
#    and mics turned off (as "Disable" in the Sound control panel: the webcam itself keeps working).
Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices;
[Guid("5CDF2C82-841E-4546-9722-0CF74078229A"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IAudioEndpointVolume { int f1(); int f2(); int f3(); void SetMasterVolumeLevel(float db, ref Guid ctx); int f5(); int f6(); int f7();
    int f8(); int f9(); int f10(); int f11(); void SetMute([MarshalAs(UnmanagedType.Bool)] bool mute, ref Guid ctx); }
[Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IMMDevice { void Activate(ref Guid iid, int ctx, IntPtr p, [MarshalAs(UnmanagedType.IUnknown)] out object o); }
[Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IMMDeviceEnumerator { int f1(); int f2(); void GetDevice([MarshalAs(UnmanagedType.LPWStr)] string id, out IMMDevice d); }
[ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")] class MMDeviceEnumerator { }
[Guid("f8679f50-850a-41cf-9c72-430f290290c8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IPolicyConfig { int f1(); int f2(); int f3(); int f4(); int f5(); int f6(); int f7(); int f8(); int f9(); int f10();
    [PreserveSig] int SetDefaultEndpoint([MarshalAs(UnmanagedType.LPWStr)] string id, int role);
    [PreserveSig] int SetEndpointVisibility([MarshalAs(UnmanagedType.LPWStr)] string id, int visible); }
[ComImport, Guid("870af99c-171d-4f9e-af0d-e63df40c2bc9")] class PolicyConfigClient { }
public static class MicApoAudio {
    public static void SetLevel(string id, float db) {
        IMMDevice d; ((IMMDeviceEnumerator)new MMDeviceEnumerator()).GetDevice(id, out d);
        Guid iid = typeof(IAudioEndpointVolume).GUID, none = Guid.Empty; object o; d.Activate(ref iid, 23, IntPtr.Zero, out o);
        var v = (IAudioEndpointVolume)o; v.SetMute(false, ref none); v.SetMasterVolumeLevel(db, ref none);
    }
    public static void SetDefault(string id) {   // console, multimedia, communications
        var p = (IPolicyConfig)new PolicyConfigClient(); for (int role = 0; role < 3; role++) p.SetDefaultEndpoint(id, role);
    }
    public static void Disable(string id) { ((IPolicyConfig)new PolicyConfigClient()).SetEndpointVisibility(id, 0); }
}
'@
$micId = "{0.0.1.00000000}.$($ep.Guid)"
foreach ($pat in @($mc.DisableMics)) {
    if (-not $pat) { continue }
    Get-Endpoints Capture | Where-Object { $_.State -eq 1 -and $_.Name -like "*$pat*" } | ForEach-Object {
        [MicApoAudio]::Disable("{0.0.1.00000000}.$($_.Guid)"); Write-Host "Mic: turned off $($_.Name)"
    }
}
if ($null -ne $mc.LevelDb -and (-not $Guard -or $newEndpoint)) {
    [MicApoAudio]::SetLevel($micId, [float]$mc.LevelDb); Write-Host "Mic: level +$($mc.LevelDb) dB"
}
if ($mc.DefaultMic) { [MicApoAudio]::SetDefault($micId); Write-Host 'Mic: default recording device' }
if ($mc.DefaultPlayback -and -not $Guard) {   # not in the guard: switching speakers by hand stays as it is
    $out = Get-Endpoints Render | Where-Object { $_.State -eq 1 -and $_.Name -like "*$($mc.DefaultPlayback)*" } | Select-Object -First 1
    if ($out) { [MicApoAudio]::SetDefault("{0.0.0.00000000}.$($out.Guid)"); Write-Host "Mic: default playback $($out.Name)" }
    else { Write-Host "Mic: no active playback device matching '$($mc.DefaultPlayback)'" -ForegroundColor Yellow }
}

# 7. The audio engine loads the effect when the device is opened anew: restart it (in the guard only for a new endpoint).
if (-not $Guard -or $newEndpoint) { Restart-Service audiosrv -Force }
if ($Guard) { return }

# 8. The guard: a copy of this script with a config of MicApo alone, and the task that runs it on new devices.
$gd = Join-Path $env:ProgramData 'win11\mic'
New-Item -ItemType Directory -Force $gd | Out-Null
Copy-Item $MyInvocation.MyCommand.Path (Join-Path $gd 'mic-apo.ps1') -Force
function ConvertTo-Psd($v) {
    if ($v -is [bool]) { if ($v) { '$true' } else { '$false' } }
    elseif ($v -is [array]) { '@(' + (($v | ForEach-Object { ConvertTo-Psd $_ }) -join ', ') + ')' }
    elseif ($v -is [string]) { "'" + $v.Replace("'", "''") + "'" }
    else { [string]::Format([Globalization.CultureInfo]::InvariantCulture, '{0}', $v) }
}
$lines = @('# copy of MicApo from the win11 repo config.psd1, for the "Mic guard" task (first-boot\mic-apo.ps1)', '@{', '    MicApo = @{')
foreach ($k in $mc.Keys) { $lines += "        $k = $(ConvertTo-Psd $mc[$k])" }
$lines += '    }', '}'
[IO.File]::WriteAllText((Join-Path $gd 'config.psd1'), ($lines -join "`r`n") + "`r`n", (New-Object Text.UTF8Encoding $true))

$trigger = New-CimInstance -ClientOnly -CimClass (Get-CimClass MSFT_TaskEventTrigger -Namespace Root/Microsoft/Windows/TaskScheduler)
$trigger.Enabled = $true
$trigger.Delay = 'PT5S'   # the audio endpoint shows up a few seconds after the USB device
$trigger.Subscription = '<QueryList><Query Id="0" Path="Microsoft-Windows-Kernel-PnP/Configuration">' +
    '<Select Path="Microsoft-Windows-Kernel-PnP/Configuration">*[System[EventID=400]]</Select></Query></QueryList>'
$ps = Join-Path $env:windir 'System32\WindowsPowerShell\v1.0\powershell.exe'
$action = New-ScheduledTaskAction -Execute 'conhost.exe' `
    -Argument "--headless `"$ps`" -NoProfile -ExecutionPolicy Bypass -File `"$gd\mic-apo.ps1`" -Guard"
$me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
$principal = New-ScheduledTaskPrincipal -UserId $me -LogonType Interactive -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances Queue `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 2)
Register-ScheduledTask -TaskName 'Mic guard' -Trigger $trigger -Action $action -Principal $principal -Settings $settings -Force | Out-Null
Write-Host 'Mic: Equalizer APO is on; task "Mic guard" keeps the mic default. Editor.exe in its folder edits the chain live.'
