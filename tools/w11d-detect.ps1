# Detect which Win11Debloat tweaks are applied on the OLD and on the NEW system. Read-only.
#   From the OLD Windows (default):  old = live,    new = offline at TargetRoot.
#   From the NEW Windows, -OldRoot O: old = offline (O:\Users\<OldUser>, O:\Windows), new = live.
# Point -RegDir at the Regfiles folder of a Win11Debloat checkout (github.com/Raphire/Win11Debloat).
# Feature names map to Win11Debloat switches (e.g. Disable_Bing_Cortana_In_Search -> -DisableBing); put them in config.psd1.
param([Parameter(Mandatory)][string]$RegDir, [string]$OldRoot, [string]$OutCsv = "$env:TEMP\w11d-detect.csv")
. "$PSScriptRoot\..\lib\common.ps1"
Assert-Admin
$cfg = Get-WinConfig
$ErrorActionPreference = 'Continue'
if ($OldRoot) { $offRoot = $OldRoot; $offUser = $cfg.OldUser } else { $offRoot = $cfg.TargetRoot; $offUser = $cfg.NewUser }
Mount-Hive 'HKLM\OFFSOFT' "$offRoot\Windows\System32\config\SOFTWARE"
Mount-Hive 'HKLM\OFFSYS' "$offRoot\Windows\System32\config\SYSTEM"
Mount-Hive 'HKU\OFFUSER' "$offRoot\Users\$offUser\NTUSER.DAT"
$oldOffline = [bool]$OldRoot

function Map-Key([string]$k, [bool]$offline) {
    if (-not $offline) {
        $k = $k -replace '^HKEY_CURRENT_USER', 'HKCU:' -replace '^HKEY_LOCAL_MACHINE', 'HKLM:' -replace '^HKEY_USERS', 'Registry::HKEY_USERS'
        if ($k -like 'HKEY_CLASSES_ROOT*') { $k = 'Registry::' + $k }
        return $k
    }
    $k = $k -replace '^HKEY_CURRENT_USER', 'Registry::HKEY_USERS\OFFUSER'
    $k = $k -replace '^HKEY_LOCAL_MACHINE\\SOFTWARE', 'Registry::HKEY_LOCAL_MACHINE\OFFSOFT'
    $k = $k -replace '^HKEY_LOCAL_MACHINE\\SYSTEM\\CurrentControlSet', 'Registry::HKEY_LOCAL_MACHINE\OFFSYS\ControlSet001'
    $k = $k -replace '^HKEY_CLASSES_ROOT', 'Registry::HKEY_LOCAL_MACHINE\OFFSOFT\Classes'
    $k
}
function Test-Item($it, [bool]$offline) {
    $path = Map-Key $it.Key $offline
    if ($it.Kind -eq 'delkey') { return -not (Test-Path -LiteralPath $path) }
    $cur = $null
    if (Test-Path -LiteralPath $path) { try { $cur = (Get-Item -LiteralPath $path).GetValue($(if ($it.Name -eq '@') { '' } else { $it.Name }), $null, 'DoNotExpandEnvironmentNames') } catch {} }
    switch ($it.Kind) {
        'delval' { $null -eq $cur }
        'dword' { ($null -ne $cur) -and ([uint32]([int64]$cur -band 0xFFFFFFFF) -eq $it.Value) }
        'string' { ($null -ne $cur) -and ([string]$cur -eq $it.Value) }
    }
}
try {
    $rows = foreach ($f in Get-ChildItem $RegDir -Filter *.reg -File) {
        $items = @(); $key = $null
        foreach ($line in ((Get-Content $f.FullName -Raw) -split "`r?`n")) {
            $l = $line.Trim()
            if ($l -match '^\[-(.+)\]$') { $items += @{ Key = $Matches[1]; Kind = 'delkey' }; $key = $null; continue }
            if ($l -match '^\[(.+)\]$') { $key = $Matches[1]; continue }
            if (-not $key) { continue }
            if ($l -match '^(@|"((?:[^"\\]|\\.)*)")=(.*)$') {
                $n = if ($Matches[1] -eq '@') { '@' } else { $Matches[2] -replace '\\\\', '\' }; $v = $Matches[3]
                if ($v -eq '-') { $items += @{ Key = $key; Name = $n; Kind = 'delval' } }
                elseif ($v -match '^dword:([0-9a-fA-F]{8})$') { $items += @{ Key = $key; Name = $n; Kind = 'dword'; Value = [Convert]::ToUInt32($Matches[1], 16) } }
                elseif ($v -match '^"(.*)"$') { $items += @{ Key = $key; Name = $n; Kind = 'string'; Value = ($Matches[1] -replace '\\\\', '\' -replace '\\"', '"') } }
            }
        }
        if (-not $items) { continue }
        $old = @($items | Where-Object { Test-Item $_ $oldOffline }).Count; $new = @($items | Where-Object { Test-Item $_ (-not $oldOffline) }).Count
        [pscustomobject]@{ Feature = $f.BaseName; Checks = $items.Count; OldMatch = $old; NewMatch = $new; OldApplied = ($old -eq $items.Count); NewApplied = ($new -eq $items.Count) }
    }
} finally { Dismount-Hive 'HKU\OFFUSER'; Dismount-Hive 'HKLM\OFFSYS'; Dismount-Hive 'HKLM\OFFSOFT' }
$rows | Export-Csv $OutCsv -NoTypeInformation -Encoding UTF8
$rows | Where-Object { $_.OldMatch -gt 0 -or $_.NewMatch -gt 0 } | Sort-Object OldApplied, NewApplied -Descending | Format-Table -AutoSize | Out-String
