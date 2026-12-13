# Make a monitor the primary one and lay the others out beside it, in a row, without opening Settings.
#   .\set-primary-display.ps1                 # list monitors
#   .\set-primary-display.ps1 -Primary 2 -Side Left   # \\.\DISPLAY2 primary, the others to its left
# The numbers are Windows' DISPLAYn device names (Settings > Display > Identify shows them).
# Runs as the signed-in user (no elevation needed); the layout is saved and survives reboots.
param([int]$Primary, [ValidateSet('Left', 'Right')][string]$Side = 'Left')
Add-Type -AssemblyName System.Windows.Forms
Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices;
public static class WinDisp {
  [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
  public struct DEVMODE {
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst=32)] public string dmDeviceName;
    public short dmSpecVersion, dmDriverVersion, dmSize, dmDriverExtra; public int dmFields;
    public int dmPositionX, dmPositionY, dmDisplayOrientation, dmDisplayFixedOutput;
    public short dmColor, dmDuplex, dmYResolution, dmTTOption, dmCollate;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst=32)] public string dmFormName;
    public short dmLogPixels; public int dmBitsPerPel, dmPelsWidth, dmPelsHeight, dmDisplayFlags, dmDisplayFrequency;
    public int dmICMMethod, dmICMIntent, dmMediaType, dmDitherType, dmReserved1, dmReserved2, dmPanningWidth, dmPanningHeight;
  }
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern bool EnumDisplaySettings(string d, int m, ref DEVMODE dm);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int ChangeDisplaySettingsEx(string d, ref DEVMODE dm, IntPtr h, uint f, IntPtr l);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int ChangeDisplaySettingsEx(string d, IntPtr dm, IntPtr h, uint f, IntPtr l);
  // Stage a new position (UPDATEREGISTRY|NORESET, plus SET_PRIMARY if asked); applied by Commit()
  public static int Stage(string dev, int x, int y, bool primary) {
    var dm = new DEVMODE(); dm.dmSize = (short)Marshal.SizeOf(typeof(DEVMODE));
    EnumDisplaySettings(dev, -1, ref dm);
    dm.dmPositionX = x; dm.dmPositionY = y; dm.dmFields = 0x20; // DM_POSITION
    return ChangeDisplaySettingsEx(dev, ref dm, IntPtr.Zero, 0x10000001u | (primary ? 0x10u : 0u), IntPtr.Zero);
  }
  public static int Commit() { return ChangeDisplaySettingsEx(null, IntPtr.Zero, IntPtr.Zero, 0, IntPtr.Zero); }
}
'@
$screens = [System.Windows.Forms.Screen]::AllScreens | Sort-Object { $_.Bounds.X }
if (-not $Primary) { $screens | Select-Object DeviceName, Primary, Bounds | Format-Table -AutoSize; return }
$dev = "\\.\DISPLAY$Primary"
$main = $screens | Where-Object DeviceName -eq $dev
if (-not $main) { throw "$dev not found. Monitors: $($screens.DeviceName -join ', ')" }
$res = @("$dev=" + [WinDisp]::Stage($dev, 0, 0, $true))
$x = if ($Side -eq 'Left') { 0 } else { $main.Bounds.Width }
foreach ($s in ($screens | Where-Object DeviceName -ne $dev)) {
    if ($Side -eq 'Left') { $x -= $s.Bounds.Width; $res += "$($s.DeviceName)=" + [WinDisp]::Stage($s.DeviceName, $x, 0, $false) }
    else { $res += "$($s.DeviceName)=" + [WinDisp]::Stage($s.DeviceName, $x, 0, $false); $x += $s.Bounds.Width }
}
$res += 'commit=' + [WinDisp]::Commit()
"results (0 = ok): $($res -join ', ')"
[System.Windows.Forms.Screen]::AllScreens | Select-Object DeviceName, Primary, Bounds | Format-Table -AutoSize
