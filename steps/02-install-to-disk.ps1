# Run on the OLD Windows. Installs a fresh Windows onto the target disk without rebooting and without a USB stick:
#   wipe + GPT partitions -> DISM apply install.wim -> inject drivers -> bcdboot -> boot entry in the CURRENT boot menu.
# DESTRUCTIVE for the target disk. The disk is identified by serial + model from config.psd1.
param([switch]$SkipPartition, [switch]$SkipApply, [switch]$SkipBoot)
. "$PSScriptRoot\..\lib\common.ps1"
Assert-Admin
$cfg = Get-WinConfig; $w = $cfg.WorkDir; $T = $cfg.TargetRoot.TrimEnd(':')
$disk = Get-TargetDisk $cfg
"Target: disk $($disk.Number) $($disk.FriendlyName) $($disk.SerialNumber.Trim()) $([math]::Round($disk.Size/1GB)) GB"

if (-not $SkipPartition) {
    $answer = Read-Host "ALL DATA on disk $($disk.Number) ($($disk.FriendlyName)) will be erased. Type the serial to continue"
    if ($answer.Trim() -ne $cfg.TargetDiskSerial) { throw 'Serial mismatch, aborted.' }
    # 'convert gpt' auto-creates an MSR; remove whatever exists, then lay out EFI + MSR + Windows ourselves.
    $dp = "select disk $($disk.Number)`r`nclean`r`nconvert gpt`r`n"
    $f = Join-Path $env:TEMP 'win-part1.txt'; Set-Content $f $dp -Encoding ascii; diskpart /s $f | Out-Null; Remove-Item $f
    Get-Partition -DiskNumber $disk.Number -ErrorAction SilentlyContinue | Remove-Partition -Confirm:$false
    $dp = "select disk $($disk.Number)`r`ncreate partition efi size=260`r`nformat quick fs=fat32 label=`"System`"`r`ncreate partition msr size=16`r`ncreate partition primary`r`nformat quick fs=ntfs label=`"Windows`"`r`nassign letter=$T`r`n"
    $f = Join-Path $env:TEMP 'win-part2.txt'; Set-Content $f $dp -Encoding ascii; diskpart /s $f | Out-Null; Remove-Item $f
    Get-Partition -DiskNumber $disk.Number | Format-Table PartitionNumber, DriveLetter, Type, @{ n = 'MB'; e = { [math]::Round($_.Size / 1MB) } } -AutoSize | Out-String
    if (-not (Test-Path "${T}:\")) { throw "${T}: not mounted after partitioning" }
}

if (-not $SkipApply) {
    $img = Get-DiskImage -ImagePath $cfg.IsoPath; if (-not $img.Attached) { $img = Mount-DiskImage -ImagePath $cfg.IsoPath -PassThru }
    $L = ($img | Get-Volume).DriveLetter
    $wim = "${L}:\sources\install.wim"; if (-not (Test-Path $wim)) { $wim = "${L}:\sources\install.esd" }
    $idx = (Get-WindowsImage -ImagePath $wim | Where-Object ImageName -eq $cfg.ImageName).ImageIndex
    if (-not $idx) { throw "Image '$($cfg.ImageName)' not in $wim" }
    "Applying '$($cfg.ImageName)' (index $idx) to ${T}:\ ..."
    dism /Apply-Image /ImageFile:$wim /Index:$idx /ApplyDir:${T}:\ /CheckIntegrity /Verify /LogPath:$w\apply.log
    if ($LASTEXITCODE) { throw "DISM apply failed ($LASTEXITCODE), see $w\apply.log" }
    if (Test-Path "$w\drivers") {
        dism /Image:${T}:\ /Add-Driver /Driver:$w\drivers /Recurse /LogPath:$w\drivers.log | Out-Null
        "drivers injected, exit $LASTEXITCODE; third-party drivers in image: $((Get-WindowsDriver -Path ${T}:\).Count)"
    }
    Dismount-DiskImage -ImagePath $cfg.IsoPath | Out-Null
}

if (-not $SkipBoot) {
    # a) Boot files on the target's own ESP (needed later, once the old disk is gone).
    #    Mount the target ESP by partition, NOT with 'mountvol /S' (that mounts the running system's ESP).
    $esp = Get-Partition -DiskNumber $disk.Number | Where-Object Type -eq 'System'
    Add-PartitionAccessPath -DiskNumber $disk.Number -PartitionNumber $esp.PartitionNumber -AccessPath 'P:\'
    try {
        bcdboot "${T}:\Windows" /s P: /f UEFI /l $cfg.Locale; if ($LASTEXITCODE) { throw 'bcdboot failed' }
        New-Item -ItemType Directory -Force "$w\bcd-target" | Out-Null; Copy-Item P:\EFI\Microsoft\Boot\BCD "$w\bcd-target\" -Force
    } finally { Remove-PartitionAccessPath -DiskNumber $disk.Number -PartitionNumber $esp.PartitionNumber -AccessPath 'P:\' }

    # b) Entry in the CURRENT boot manager. On the MSI PRO H610M-G the firmware refused to boot the new disk's
    #    bootmgr directly (0xc0000098 "BCD does not contain valid OS info", though it booted fine in Hyper-V);
    #    booting the new Windows through the old disk's boot menu works.
    bcdedit /export "$w\bcd-system-backup" | Out-Null
    $o = bcdedit /create /d "Windows 11 NEW" /application osloader | Out-String
    $new = [regex]::Match($o, '\{[0-9a-f-]{36}\}').Value; if (-not $new) { throw $o }
    foreach ($a in @(@('device', "partition=${T}:"), @('osdevice', "partition=${T}:"), @('path', '\Windows\system32\winload.efi'),
                     @('systemroot', '\Windows'), @('locale', $cfg.Locale), @('inherit', '{bootloadersettings}'), @('nx', 'OptIn'),
                     @('bootmenupolicy', 'Standard'), @('isolatedcontext', 'Yes'), @('allowedinmemorysettings', '0x15000075'))) {
        bcdedit /set $new $a[0] $a[1] | Out-Null; if ($LASTEXITCODE) { Write-Warning "bcdedit $($a[0]) failed" } }
    bcdedit /set '{current}' description 'Windows 11 OLD' | Out-Null
    bcdedit /displayorder $new '{current}' | Out-Null
    bcdedit /default $new | Out-Null
    bcdedit /timeout 15 | Out-Null
    bcdedit /set '{bootmgr}' displaybootmenu yes | Out-Null
    powercfg /h off   # hibernation/fast startup on the old system would lock its disk when switching between the two
    "Boot entry $new added. Reboot -> 'Windows 11 NEW' -> finish OOBE (local account), then come back to the old system for step 04."
}
