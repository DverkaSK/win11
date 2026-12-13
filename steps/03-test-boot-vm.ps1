# Optional: boot the target disk in a Hyper-V Gen2 VM (Secure Boot on) and save screenshots, so you don't have
# to reboot the real PC to see whether the boot menu / setup screen appears. Needs Hyper-V enabled.
# The disk is taken offline for the VM and brought back online afterwards.
param([int]$Seconds = 30, [string]$OutDir = "$env:TEMP\win-boot-test", [switch]$PressDown)
. "$PSScriptRoot\..\lib\common.ps1"
Assert-Admin
$cfg = Get-WinConfig; $disk = Get-TargetDisk $cfg; $name = 'WinBootTest'
Add-Type -AssemblyName System.Drawing
New-Item -ItemType Directory -Force $OutDir | Out-Null
$ns = 'root\virtualization\v2'

Write-VolumeCache -DriveLetter $cfg.TargetRoot.TrimEnd(':') -ErrorAction SilentlyContinue
Set-Disk -Number $disk.Number -IsOffline $true
try {
    if (-not (Get-VM -Name $name -ErrorAction SilentlyContinue)) {
        New-VM -Name $name -Generation 2 -MemoryStartupBytes 4GB -NoVHD -Path (Join-Path $cfg.WorkDir 'hv') | Out-Null
        Set-VMProcessor -VMName $name -Count 2
        Set-VM -Name $name -AutomaticCheckpointsEnabled $false -CheckpointType Disabled
        Get-VMNetworkAdapter -VMName $name | Remove-VMNetworkAdapter
    }
    Get-VMHardDiskDrive -VMName $name | Remove-VMHardDiskDrive
    Add-VMHardDiskDrive -VMName $name -ControllerType SCSI -DiskNumber $disk.Number
    Set-VMFirmware -VMName $name -FirstBootDevice (Get-VMHardDiskDrive -VMName $name) -EnableSecureBoot On -SecureBootTemplate MicrosoftWindows

    $svc = Get-CimInstance -Namespace $ns -ClassName Msvm_VirtualSystemManagementService
    function Save-Shot($path) {
        # GetVirtualSystemThumbnailImage returns RGB565; 800x600 may come back a few bytes longer than W*H*2.
        $cs = Get-CimInstance -Namespace $ns -ClassName Msvm_ComputerSystem -Filter "ElementName='$name'"
        $vssd = Get-CimAssociatedInstance -InputObject $cs -ResultClassName Msvm_VirtualSystemSettingData | Where-Object VirtualSystemType -eq 'Microsoft:Hyper-V:System:Realized'
        $W = 800; $H = 600
        $r = Invoke-CimMethod -InputObject $svc -MethodName GetVirtualSystemThumbnailImage -Arguments @{ TargetSystem = $vssd; WidthPixels = [uint16]$W; HeightPixels = [uint16]$H }
        $data = [byte[]]$r.ImageData; if (-not $data -or $data.Length -lt $W * $H * 2) { return }
        $bmp = New-Object System.Drawing.Bitmap $W, $H, ([System.Drawing.Imaging.PixelFormat]::Format16bppRgb565)
        $bd = $bmp.LockBits((New-Object System.Drawing.Rectangle 0, 0, $W, $H), 'WriteOnly', $bmp.PixelFormat)
        for ($y = 0; $y -lt $H; $y++) { [Runtime.InteropServices.Marshal]::Copy($data, $y * $W * 2, [IntPtr]($bd.Scan0.ToInt64() + $y * $bd.Stride), $W * 2) }
        $bmp.UnlockBits($bd); $bmp.Save($path, [System.Drawing.Imaging.ImageFormat]::Png); $bmp.Dispose()
    }
    Start-VM -Name $name
    try {
        for ($i = 1; $i -le $Seconds; $i++) {
            Start-Sleep 1
            if ($PressDown) { try { $cs = Get-CimInstance -Namespace $ns -ClassName Msvm_ComputerSystem -Filter "ElementName='$name'"
                    $kb = Get-CimAssociatedInstance -InputObject $cs -ResultClassName Msvm_Keyboard
                    Invoke-CimMethod -InputObject $kb -MethodName TypeKey -Arguments @{ KeyCode = [uint32]0x28 } | Out-Null } catch {} }
            try { Save-Shot (Join-Path $OutDir ('s{0:D2}.png' -f $i)) } catch {}
        }
    } finally { Stop-VM -Name $name -TurnOff -Force }
    Get-VMHardDiskDrive -VMName $name | Remove-VMHardDiskDrive
} finally {
    Set-Disk -Number $disk.Number -IsOffline $false
}
"Screenshots: $OutDir ($((Get-ChildItem $OutDir -Filter *.png).Count)). The VM '$name' is kept; Remove-VM $name -Force to delete it."
