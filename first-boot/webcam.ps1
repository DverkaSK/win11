# Webcam image settings (config.psd1 -> Webcam): brightness, contrast, backlight compensation and the like, set in the
# camera itself through DirectShow, so every app gets them (Telegram, Discord, OBS, the browser).
# A UVC camera forgets them when it is unplugged or the PC restarts, so the task "Webcam settings" puts them back at
# logon and whenever a device is plugged in (a copy of this script and its config live in %ProgramData%\win11\webcam).
# Share = $true turns on the Windows camera policy "AutoShare" (Windows 11 24H2+): every camera can be used by several
# apps at once (OBS and a call, Telegram and the browser) instead of the first one locking it.
#   -Guard  = run from that task: only apply, quietly, if the camera is there.
param([switch]$Guard)
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$cfgFile = if ($Guard) { Join-Path $here 'config.psd1' } else { Join-Path (Split-Path $here) 'config.psd1' }
$wc = (Import-PowerShellDataFile $cfgFile).Webcam

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;

[ComImport, Guid("29840822-5B84-11D0-BD3B-00A0C911CE86"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface ICreateDevEnum { [PreserveSig] int CreateClassEnumerator([In] ref Guid cls, out IEnumMoniker e, int flags); }

[ComImport, Guid("55272A00-42CB-11CE-8135-00AA004BB851"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IPropertyBag {
    [PreserveSig] int Read([MarshalAs(UnmanagedType.LPWStr)] string name, [MarshalAs(UnmanagedType.Struct)] out object v, IntPtr log);
    [PreserveSig] int Write(string name, ref object v);
}

[ComImport, Guid("C6E13360-30AC-11d0-A18C-00A0C9118956"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IAMVideoProcAmp {
    [PreserveSig] int GetRange(int p, out int min, out int max, out int step, out int def, out int caps);
    [PreserveSig] int Set(int p, int v, int flags);
    [PreserveSig] int Get(int p, out int v, out int flags);
}

[ComImport, Guid("C6E13370-30AC-11d0-A18C-00A0C9118956"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IAMCameraControl {
    [PreserveSig] int GetRange(int p, out int min, out int max, out int step, out int def, out int caps);
    [PreserveSig] int Set(int p, int v, int flags);
    [PreserveSig] int Get(int p, out int v, out int flags);
}

public static class Win11Webcam {
    public static readonly string[] Amp = { "Brightness", "Contrast", "Hue", "Saturation", "Sharpness", "Gamma", "ColorEnable",
                                            "WhiteBalance", "BacklightComp", "Gain", "PowerlineFreq" };
    public static readonly string[] Cam = { "Pan", "Tilt", "Roll", "Zoom", "Exposure", "Iris", "Focus" };

    static object Find(string name) {
        var de = (ICreateDevEnum)Activator.CreateInstance(Type.GetTypeFromCLSID(new Guid("62BE5D10-60EB-11d0-BD3B-00A0C911CE86")));
        var cat = new Guid("860BB310-5D01-11d0-BD3B-00A0C911CE86");   // video input devices
        IEnumMoniker em;
        if (de.CreateClassEnumerator(ref cat, out em, 0) != 0 || em == null) return null;
        var ms = new IMoniker[1];
        while (em.Next(1, ms, IntPtr.Zero) == 0) {
            object bag, v; var iidBag = typeof(IPropertyBag).GUID;
            ms[0].BindToStorage(null, null, ref iidBag, out bag);
            ((IPropertyBag)bag).Read("FriendlyName", out v, IntPtr.Zero);
            if (v as string == name) {
                object f; var iidF = new Guid("56a86895-0ad4-11ce-b03a-0020af0ba770");   // IBaseFilter
                ms[0].BindToObject(null, null, ref iidF, out f); return f;
            }
        }
        return null;
    }

    // value "auto" = the camera's own automatic mode for that setting
    public static string Apply(string name, string[] keys, string[] values) {
        var f = Find(name);
        if (f == null) return null;
        var a = f as IAMVideoProcAmp; var c = f as IAMCameraControl; var done = new System.Text.StringBuilder();
        try {
            for (int i = 0; i < keys.Length; i++) {
                int ai = Array.IndexOf(Amp, keys[i]), ci = Array.IndexOf(Cam, keys[i]);
                if (ai < 0 && ci < 0) throw new ArgumentException("unknown webcam setting " + keys[i]);
                bool auto = values[i] == "auto"; int v = 0, fl;
                if (auto) { if (ai >= 0) a.Get(ai, out v, out fl); else c.Get(ci, out v, out fl); }
                else v = int.Parse(values[i]);
                int hr = ai >= 0 ? a.Set(ai, v, auto ? 1 : 2) : c.Set(ci, v, auto ? 1 : 2);
                done.AppendFormat("{0}={1}{2} ", keys[i], values[i], hr == 0 ? "" : " (refused 0x" + hr.ToString("X") + ")");
            }
        } finally { Marshal.ReleaseComObject(f); }
        return done.ToString().Trim();
    }
}
'@

$keys = [string[]]@($wc.Settings.Keys); $vals = [string[]]@($wc.Settings.Keys | ForEach-Object { [string]$wc.Settings[$_] })
$res = [Win11Webcam]::Apply($wc.Device, $keys, $vals)
if ($Guard) { return }
if ($wc.Share) {   # apps that already hold the camera get it shared only after they open it again
    New-Item 'HKLM:\SOFTWARE\Policies\Microsoft\Camera' -Force | Out-Null
    Set-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Camera' ConfigureCameraOptions 1 -Type DWord   # 1 AutoShare, 2 SafeMode
    Write-Host 'Webcam: shared between apps (policy ConfigureCameraOptions = AutoShare)'
}
if ($null -eq $res) { Write-Host "Webcam: '$($wc.Device)' not found, settings will be applied when it is plugged in" }
else { Write-Host "Webcam: $res" }

# The guard: a copy of this script with a config of Webcam alone, and the task that runs it.
$gd = Join-Path $env:ProgramData 'win11\webcam'
New-Item -ItemType Directory -Force $gd | Out-Null
Copy-Item $MyInvocation.MyCommand.Path (Join-Path $gd 'webcam.ps1') -Force
$lines = @('# copy of Webcam from the win11 repo config.psd1, for the "Webcam settings" task (first-boot\webcam.ps1)', '@{',
           "    Webcam = @{ Device = '$($wc.Device.Replace("'", "''"))'", '                Settings = @{')
foreach ($k in $wc.Settings.Keys) { $v = $wc.Settings[$k]; $lines += "                    $k = $(if ($v -is [string]) { "'$v'" } else { $v })" }
$lines += '                } }', '}'
[IO.File]::WriteAllText((Join-Path $gd 'config.psd1'), ($lines -join "`r`n") + "`r`n", (New-Object Text.UTF8Encoding $true))

$plug = New-CimInstance -ClientOnly -CimClass (Get-CimClass MSFT_TaskEventTrigger -Namespace Root/Microsoft/Windows/TaskScheduler)
$plug.Enabled = $true
$plug.Delay = 'PT5S'   # the camera's video device shows up a few seconds after the USB device
$plug.Subscription = '<QueryList><Query Id="0" Path="Microsoft-Windows-Kernel-PnP/Configuration">' +
    '<Select Path="Microsoft-Windows-Kernel-PnP/Configuration">*[System[EventID=400]]</Select></Query></QueryList>'
$me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
$logon = New-ScheduledTaskTrigger -AtLogOn -User $me; $logon.Delay = 'PT20S'
$ps = Join-Path $env:windir 'System32\WindowsPowerShell\v1.0\powershell.exe'
$action = New-ScheduledTaskAction -Execute 'conhost.exe' `
    -Argument "--headless `"$ps`" -NoProfile -ExecutionPolicy Bypass -File `"$gd\webcam.ps1`" -Guard"
$principal = New-ScheduledTaskPrincipal -UserId $me -LogonType Interactive -RunLevel Limited
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 1)
Register-ScheduledTask -TaskName 'Webcam settings' -Trigger $logon, $plug -Action $action -Principal $principal -Settings $settings -Force | Out-Null
Write-Host 'Webcam: task "Webcam settings" puts them back at logon and when the camera is plugged in.'
