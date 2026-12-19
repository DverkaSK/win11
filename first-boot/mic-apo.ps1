# Microphone processing without SteelSeries GG / Sonar: Equalizer APO (GPLv2) on the mic endpoint with a VST chain
# high-pass -> RNNoise noise suppression -> EQ -> TDR Kotelnikov compressor -> LoudMax limiter (mic-apo.txt).
# Does what Equalizer APO's Device Selector does when the device is ticked, without its window, then sets the mic's
# own level and the default devices. Settings: MicApo in config.psd1. Rerun after replacing the mic.
#
# Plugins: werman/noise-suppression-for-voice (GPL-3), TDR Kotelnikov and LoudMax (freeware, closed source); downloaded
# from their authors' sites, not kept in the repo.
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

# 1. Equalizer APO. SourceForge serves the file only without a browser User-Agent.
if (-not (Test-Path "$apo\EqualizerAPO.dll")) {
    Write-Host 'Mic: installing Equalizer APO'
    $setup = Get-File "https://sourceforge.net/projects/equalizerapo/files/$($mc.ApoVersion)/EqualizerAPO-x64-$($mc.ApoVersion).exe/download" 'apo-setup.exe'
    Start-Process $setup '/S' -Wait
    Start-Sleep 3
    Get-Process DeviceSelector -ErrorAction SilentlyContinue | Stop-Process -Force   # the installer opens it; done below
}

# 2. VST plugins into EqualizerAPO\VSTPlugins (VSTPlugin: Library paths are relative to it).
$vst = Join-Path $apo 'VSTPlugins'
New-Item -ItemType Directory -Force $vst | Out-Null
$plugins = @(
    @{ Dll = 'rnnoise_mono.dll';   Zip = 'rnnoise.zip';    Inner = 'win-rnnoise\vst\rnnoise_mono.dll'
       Url = 'https://github.com/werman/noise-suppression-for-voice/releases/download/v1.22/win-rnnoise.zip' }
    @{ Dll = 'TDR Kotelnikov.dll'; Zip = 'kotelnikov.zip'; Inner = 'TDR Kotelnikov (no installer)\VST2\x64\TDR Kotelnikov.dll'
       Url = 'https://www.tokyodawn.net/labs/Kotelnikov/1.6.7/TDR%20Kotelnikov%20(no%20installer).zip' }
    @{ Dll = 'LoudMax64.dll';      Zip = 'loudmax.zip';    Inner = 'LoudMax64.dll'   # Dropbox needs its rlkey
       Url = 'https://www.dropbox.com/scl/fi/32w2qx7qtr8d14bzzrnwr/LoudMax_v1_47_WIN_VST2.zip?rlkey=8nnbs9speatvm40fy9iax69kb&dl=1' }
)
foreach ($p in $plugins) {
    if (Test-Path (Join-Path $vst $p.Dll)) { continue }
    $zip = Get-File $p.Url $p.Zip
    $x = Join-Path $tmp ([IO.Path]::GetFileNameWithoutExtension($p.Zip))
    Expand-Archive $zip $x -Force
    $src = Join-Path $x $p.Inner
    if (-not (Test-Path $src)) { $src = Get-ChildItem $x -Recurse -Filter $p.Dll | Select-Object -First 1 -ExpandProperty FullName }
    if (-not $src) { throw "no $($p.Dll) in $($p.Url)" }
    Copy-Item $src (Join-Path $vst $p.Dll) -Force
    Write-Host "Mic: + $($p.Dll)"
}

# 3. The capture endpoint, by name ("Микрофон (fifine Microphone)": description + interface name).
$capture = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\Capture'
function Get-Endpoint($root, $pattern) {
    foreach ($k in Get-ChildItem $root) {
        if ((Get-ItemProperty $k.PSPath).DeviceState -ne 1) { continue }
        $pr = Get-ItemProperty "$($k.PSPath)\Properties"
        $full = "$($pr.'{a45c254e-df1c-4efd-8020-67d146a850e0},2') ($($pr.'{b3f8fa53-0004-438e-9003-51a46e139bfc},6'))"
        if ($full -like "*$pattern*") { return [pscustomobject]@{ Key = $k; Guid = $k.PSChildName; Name = $full } }
    }
}
$ep = Get-Endpoint $capture $mc.Device
if (-not $ep) { throw "no active microphone matching '$($mc.Device)' (is it plugged in?)" }
Write-Host "Mic: $($ep.Name)"

# 4. What Device Selector writes for a capture device: Equalizer APO as the stream effect (SFX), and an empty
#    "Child APOs" entry (the device had no effects of its own to chain). Administrators may set values in FxProperties.
#    The key is opened for SetValue only: that is all Administrators have (Set-ItemProperty asks for more and is refused).
$sfx = '{d04e05a6-594b-4fb6-a80d-01af5eed7d1d}'
$fxPath = "SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\Capture\$($ep.Guid)\FxProperties"
$fx = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($fxPath, [Microsoft.Win32.RegistryKeyPermissionCheck]::ReadWriteSubTree,
    [Security.AccessControl.RegistryRights] 'SetValue, QueryValues')
if (-not $fx) { throw "no FxProperties key for $($ep.Name)" }
$old = $fx.GetValue("$sfx,5")
if ($old -and $old -ne '{EACD2258-FCAC-4FF4-B36D-419E924A6D79}') {
    Write-Host "Mic: the device has its own effect $old; it is replaced (Device Selector would chain it)" -ForegroundColor Yellow
}
$fx.SetValue("$sfx,5", '{EACD2258-FCAC-4FF4-B36D-419E924A6D79}', 'String')
$fx.SetValue('{d3993a3f-99c2-4402-b5ec-a92a0367664b},5', [string[]]@('{C18E2F7E-933D-4965-B7D1-1EEF228D2AF3}'), 'MultiString')
$fx.Close()
$child = "HKLM:\SOFTWARE\EqualizerAPO\Child APOs\$($ep.Guid)"
New-Item $child -Force | Out-Null
foreach ($i in 1, 2, 5, 6, 7) { Set-ItemProperty $child "$sfx,$i" '!VALUE' }
Set-ItemProperty $child PreMixChild ''; Set-ItemProperty $child PostMixChild ''
Set-ItemProperty $child AllowSilentBufferModification 'false'; Set-ItemProperty $child Version '2'

# 5. config.txt: only this device is processed (the Device: pattern is matched against its name).
$chain = Get-Content (Join-Path $here $mc.Chain) -Raw -Encoding UTF8
$conf = Join-Path $apo 'config\config.txt'
if ((Test-Path $conf) -and -not (Test-Path "$conf.default")) { Copy-Item $conf "$conf.default" }
[IO.File]::WriteAllText($conf, "# written by first-boot\mic-apo.ps1 from $($mc.Chain)`r`nDevice: $($mc.Device)`r`n$chain",
    (New-Object Text.UTF8Encoding $true))

# 6. The mic's own level (applied inside the device, before USB: cleaner than gain in software) and default devices.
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
    [PreserveSig] int SetDefaultEndpoint([MarshalAs(UnmanagedType.LPWStr)] string id, int role); }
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
}
'@
$micId = "{0.0.1.00000000}.$($ep.Guid)"
if ($null -ne $mc.LevelDb) { [MicApoAudio]::SetLevel($micId, [float]$mc.LevelDb); Write-Host "Mic: level +$($mc.LevelDb) dB" }
if ($mc.DefaultMic) { [MicApoAudio]::SetDefault($micId); Write-Host 'Mic: default recording device' }
if ($mc.DefaultPlayback) {
    $out = Get-Endpoint 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\Render' $mc.DefaultPlayback
    if ($out) { [MicApoAudio]::SetDefault("{0.0.0.00000000}.$($out.Guid)"); Write-Host "Mic: default playback $($out.Name)" }
    else { Write-Host "Mic: no active playback device matching '$($mc.DefaultPlayback)'" -ForegroundColor Yellow }
}

# 7. The audio engine loads the effect when the device is opened anew: restart it.
Restart-Service audiosrv -Force
Write-Host 'Mic: Equalizer APO is on; Editor.exe in its folder shows and edits the chain live.'
