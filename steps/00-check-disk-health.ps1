# Is the system disk dying? NVMe SMART log + bad-block / NTFS events. Read-only.
param([int]$DiskNumber = (Get-Partition -DriveLetter C).DiskNumber, [int]$Days = 60)
. "$PSScriptRoot\..\lib\common.ps1"
Assert-Admin

Get-PhysicalDisk | ForEach-Object { $c = $_ | Get-StorageReliabilityCounter
    [pscustomobject]@{ Disk = $_.FriendlyName; Health = $_.HealthStatus; Wear = $c.Wear; TempC = $c.Temperature
        ReadErrUncorrected = $c.ReadErrorsUncorrected; PowerOnHours = $c.PowerOnHours } } | Format-Table -AutoSize | Out-String

if ((Get-PhysicalDisk | Where-Object DeviceId -eq "$DiskNumber").BusType -eq 'NVMe') {
    Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices; using Microsoft.Win32.SafeHandles;
public static class NvmeSmart {
  [DllImport("kernel32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
  static extern SafeFileHandle CreateFile(string n, uint a, uint s, IntPtr sa, uint c, uint f, IntPtr t);
  [DllImport("kernel32.dll", SetLastError=true)]
  static extern bool DeviceIoControl(SafeFileHandle h, uint code, byte[] inb, int inl, byte[] outb, int outl, out int ret, IntPtr ov);
  public static byte[] Read(int disk) {
    var h = CreateFile(@"\\.\PhysicalDrive"+disk, 0xC0000000, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
    if (h.IsInvalid) throw new Exception("open failed " + Marshal.GetLastWin32Error());
    int len = 8 + 40 + 512; byte[] b = new byte[len]; int p = 8;
    BitConverter.GetBytes(50).CopyTo(b,0); BitConverter.GetBytes(0).CopyTo(b,4);           // ProtocolSpecificProperty, standard query
    BitConverter.GetBytes(3).CopyTo(b,p); BitConverter.GetBytes(2).CopyTo(b,p+4);           // NVMe, log page
    BitConverter.GetBytes(2).CopyTo(b,p+8); BitConverter.GetBytes(40).CopyTo(b,p+16); BitConverter.GetBytes(512).CopyTo(b,p+20); // log 02h
    int r; if (!DeviceIoControl(h, 0x2D1400, b, len, b, len, out r, IntPtr.Zero)) throw new Exception("ioctl failed " + Marshal.GetLastWin32Error());
    byte[] o = new byte[512]; Array.Copy(b, p+40, o, 0, 512); return o;
  }
}
'@ -ErrorAction SilentlyContinue
    $d = [NvmeSmart]::Read($DiskNumber)
    function U128($o) { [decimal][BitConverter]::ToUInt64($d, $o) + [decimal][BitConverter]::ToUInt64($d, $o + 8) * 18446744073709551616 }
    [pscustomobject]@{ CriticalWarning = '0x{0:X2}' -f $d[0]; TempC = [BitConverter]::ToUInt16($d, 1) - 273
        AvailableSpare = "$($d[3])%"; PercentageUsed = "$($d[5])%"; DataWrittenTB = [math]::Round((U128 48) * 512000 / 1e12, 2)
        PowerOnHours = U128 128; UnsafeShutdowns = U128 144; MediaErrors = U128 160 } | Format-List | Out-String
}

$since = (Get-Date).AddDays(-$Days)
$bad = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'disk'; Id = 7; StartTime = $since } -ErrorAction SilentlyContinue |
    Where-Object { $_.Message -match "Harddisk$DiskNumber" })
$ntfs = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Ntfs'; Id = 55; StartTime = $since } -ErrorAction SilentlyContinue)
"Bad-block events (disk $DiskNumber, $Days days): $($bad.Count); first: $(($bad | Select-Object -Last 1).TimeCreated)"
"NTFS corruption events (id 55): $($ntfs.Count)"
if ($bad.Count -gt 0) { 'Verdict: the disk has unreadable sectors. Migrate off it.' } else { 'Verdict: no bad-block events.' }
