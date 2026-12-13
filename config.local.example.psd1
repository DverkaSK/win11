# Example. Copy to config.local.psd1 (git-ignored) and fill in this machine's values.
# Anything here overrides config.psd1; any other key of config.psd1 may be overridden too.
@{
    OldUser          = 'OldName'                   # profile folder on the Windows being replaced (C:\Users\OldName)
    NewUser          = 'newname'                   # account + profile folder on the new Windows
    TargetDiskSerial = 'XXXXXXXXXXXXXXX'           # disk that receives the new Windows: Get-Disk | ft Number, FriendlyName, SerialNumber
    TargetDiskModel  = 'Samsung SSD 870 EVO 500GB' # FriendlyName of that disk, checked together with the serial
    IsoPath          = 'D:\WinInstall\Win11_x64.iso'
    ParkDir          = 'D:\Park'                   # where ParkPaths go instead of the new system disk
    RootCertSubjects = @()                         # root certificates to carry over, e.g. @('CN=MY-PC') for a self-signed dev cert
}
