# Shared helpers. Dot-source from scripts:  . "$PSScriptRoot\..\lib\common.ps1"
$ErrorActionPreference = 'Stop'
$script:RepoRoot = Split-Path -Parent $PSScriptRoot

# config.psd1 (shared, in git) + config.local.psd1 (this machine, git-ignored) on top.
function Import-WinConfig([string]$Dir) {
    $c = Import-PowerShellDataFile (Join-Path $Dir 'config.psd1')
    $local = Join-Path $Dir 'config.local.psd1'
    if (-not (Test-Path $local)) { throw "No $local : copy config.local.example.psd1 to config.local.psd1 and fill it in." }
    $l = Import-PowerShellDataFile $local
    foreach ($k in $l.Keys) { $c[$k] = $l[$k] }
    foreach ($k in 'OldUser', 'NewUser') { if (-not $c[$k]) { throw "$k is not set in config.local.psd1" } }
    $c
}

function Get-WinConfig {
    $c = Import-WinConfig $script:RepoRoot
    $c.OldProfile = "C:\Users\$($c.OldUser)"
    $c.NewProfile = "$($c.TargetRoot)\Users\$($c.NewUser)"
    $c
}

function Assert-Admin {
    $p = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Run from an elevated PowerShell.' }
}

# The target disk is found by serial, never by number: disk numbers change between boots.
function Get-TargetDisk($cfg) {
    $d = Get-Disk | Where-Object { $_.SerialNumber -and $_.SerialNumber.Trim() -eq $cfg.TargetDiskSerial }
    if (-not $d) { throw "Target disk with serial $($cfg.TargetDiskSerial) not found" }
    if ($d.FriendlyName -ne $cfg.TargetDiskModel) { throw "Disk $($d.Number) model '$($d.FriendlyName)' != '$($cfg.TargetDiskModel)'" }
    if ($d.IsBoot -or $d.IsSystem) { throw "Disk $($d.Number) is the running system disk" }
    $d
}

# robocopy wrapper: returns the exit code (0-7 = ok, >=8 = failures). Read errors land in the log as 'ERROR 23'.
function Invoke-Robo([string]$Src, [string]$Dst, [string]$Log, [string[]]$Extra = @()) {
    $ra = @($Src, $Dst, '/E', '/COPY:DAT', '/DCOPY:DAT', '/XJ', '/R:1', '/W:1', '/MT:16', '/NP', '/NFL', '/NDL') + $Extra
    if ($Log) { $ra += "/LOG+:$Log" }
    robocopy @ra | Out-Null
    $LASTEXITCODE
}

# Delete a tree that may contain >260-char paths (Remove-Item in PS 5.1 fails on those).
function Remove-LongTree([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $empty = Join-Path $env:TEMP "empty-$(Get-Random)"; New-Item -ItemType Directory $empty | Out-Null
    robocopy $empty $Path /MIR /NFL /NDL /NJH /NJS /R:0 /W:0 | Out-Null
    Remove-Item -LiteralPath $Path -Recurse -Force; Remove-Item $empty
}

# Offline hives. Always unload in finally; GC first or unload fails with "access denied".
function Mount-Hive([string]$Name, [string]$File) { reg load $Name $File | Out-Null; if ($LASTEXITCODE) { throw "reg load $Name failed" } }
function Dismount-Hive([string]$Name) {
    [gc]::Collect(); [gc]::WaitForPendingFinalizers(); Start-Sleep 1
    reg unload $Name 2>$null | Out-Null
    if ($LASTEXITCODE) { Start-Sleep 2; [gc]::Collect(); reg unload $Name | Out-Null }
}

# Regex that matches C:\Users\<Old> as a whole path component.
function New-ProfileRegex([string]$OldUser) { [regex]('(?i)C:\\Users\\' + [regex]::Escape($OldUser) + '(?=\\|$|;|"|\s)') }

# Copy a registry subtree, rewriting C:\Users\<Old> -> C:\Users\<New> in string values.
function Copy-RegTree([Microsoft.Win32.RegistryKey]$Src, [Microsoft.Win32.RegistryKey]$Dst, [regex]$Rx, [string]$NewProfile, [string[]]$OnlyNames, [string[]]$SkipNames, [switch]$Recurse) {
    foreach ($n in $Src.GetValueNames()) {
        if ($OnlyNames -and $n -notin $OnlyNames) { continue }
        if ($SkipNames -and $n -in $SkipNames) { continue }
        $v = $Src.GetValue($n, $null, 'DoNotExpandEnvironmentNames'); $k = $Src.GetValueKind($n)
        if ($k -in 'String', 'ExpandString') { $v = $Rx.Replace([string]$v, $NewProfile.Replace('$', '$$')) }
        elseif ($k -eq 'MultiString') { $v = [string[]]@($v | ForEach-Object { $Rx.Replace($_, $NewProfile.Replace('$', '$$')) }) }
        try { $Dst.SetValue($n, $v, $k) } catch { Write-Warning "denied: $($Dst.Name) | $n" }
    }
    if ($Recurse) {
        foreach ($s in $Src.GetSubKeyNames()) {
            $a = $Src.OpenSubKey($s); if (-not $a) { continue }
            $b = $Dst.CreateSubKey($s); Copy-RegTree $a $b $Rx $NewProfile -Recurse; $a.Close(); $b.Close()
        }
    }
}
