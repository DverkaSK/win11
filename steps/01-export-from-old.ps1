# Run on the OLD Windows. Saves everything that has to be captured from the live system into WorkDir:
# product key, drivers in use, app list, Wi-Fi profiles, extra root certs. Non-destructive.
. "$PSScriptRoot\..\lib\common.ps1"
Assert-Admin
$cfg = Get-WinConfig; $w = $cfg.WorkDir
New-Item -ItemType Directory -Force $w | Out-Null

# 1. Product key (decoded from DigitalProductId). A retail/digital license is tied to the motherboard anyway,
#    the key is just insurance.
$id = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').DigitalProductId
$k = $id[52..66]; $chars = 'BCDFGHJKMPQRTVWXY2346789'
$isWin8 = [int](($k[14] / 6) -band 1); $k[14] = ($k[14] -band 0xF7) -bor (($isWin8 -band 2) * 4)
$out = ''; $last = 0
for ($i = 24; $i -ge 0; $i--) { $cur = 0; for ($j = 14; $j -ge 0; $j--) { $cur = $cur * 256 -bxor $k[$j]; $k[$j] = [math]::Floor($cur / 24); $cur = $cur % 24 }; $out = $chars[$cur] + $out; $last = $cur }
if ($isWin8) { $out = $out.Substring(1); $out = $out.Substring(0, $last) + 'N' + $out.Substring($last) }
$key = ($out -split '(.{5})' | Where-Object { $_ }) -join '-'
$board = Get-CimInstance Win32_BaseBoard
"Windows product key: $key`r`nMotherboard: $($board.Manufacturer) $($board.Product)`r`nSaved: $(Get-Date -Format 'yyyy-MM-dd')" | Set-Content "$w\windows-key.txt" -Encoding UTF8
"key saved (ends with $($key.Substring($key.Length - 5)))"

# 2. Drivers actually used by present devices, one folder per oemNN.inf.
#    (Export-WindowsDriver dies on the first unreadable file; pnputil per driver doesn't.)
$drvDir = "$w\drivers"; Remove-LongTree $drvDir; New-Item -ItemType Directory $drvDir | Out-Null
$infs = Get-CimInstance Win32_PnPSignedDriver | Where-Object { $_.InfName -like 'oem*.inf' } | Select-Object -ExpandProperty InfName -Unique
foreach ($inf in $infs) {
    $dir = "$drvDir\$($inf -replace '\.inf$')"; New-Item -ItemType Directory $dir | Out-Null
    pnputil /export-driver $inf $dir | Out-Null
    "driver {0,-10} exit={1}" -f $inf, $LASTEXITCODE
}

# 3. Apps: winget export + extra ids, and the list of programs winget doesn't know.
winget export -o "$w\winget-apps.json" --accept-source-agreements --disable-interactivity | Out-Null
$j = Get-Content "$w\winget-apps.json" -Raw | ConvertFrom-Json
$ids = @($j.Sources | ForEach-Object { $_.Packages.PackageIdentifier }) + $cfg.ExtraWingetIds | Sort-Object -Unique
$ids | Set-Content "$w\apps.txt" -Encoding UTF8
"apps.txt: $($ids.Count) winget ids"
$installed = Get-ItemProperty 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue |
    Where-Object { $_.DisplayName -and -not $_.SystemComponent -and -not $_.ParentKeyName } | Select-Object -ExpandProperty DisplayName -Unique | Sort-Object
$installed | Set-Content "$w\all-programs.txt" -Encoding UTF8
"all-programs.txt: $($installed.Count) entries (compare with apps.txt by hand for the manual installs)"

# 4. Wi-Fi profiles with keys in clear text (delete the folder once migrated).
$wifi = "$w\wifi"; New-Item -ItemType Directory -Force $wifi | Out-Null
netsh wlan export profile key=clear folder=$wifi | Out-Null
"wifi profiles: $((Get-ChildItem $wifi -Filter *.xml).Count)"

# 5. Extra root certificates.
$certs = "$w\certs"; New-Item -ItemType Directory -Force $certs | Out-Null
foreach ($s in $cfg.RootCertSubjects) {
    $c = Get-ChildItem Cert:\LocalMachine\Root, Cert:\CurrentUser\Root | Where-Object Subject -eq $s | Select-Object -First 1
    if ($c) { Export-Certificate -Cert $c -FilePath "$certs\$(($s -replace '^CN=') -replace '[^\w.-]', '_').cer" | Out-Null; "cert: $s" } else { "cert NOT found: $s" }
}

# 6. Snapshot of startup entries, for checking later that nothing got lost.
$runs = foreach ($rk in 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run', 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Run', 'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Run') {
    $p = Get-ItemProperty $rk -ErrorAction SilentlyContinue; if ($p) { $p.PSObject.Properties | Where-Object Name -notlike 'PS*' | ForEach-Object { "$rk | $($_.Name) = $($_.Value)" } } }
$runs | Set-Content "$w\startup-old.txt" -Encoding UTF8
"startup-old.txt: $($runs.Count) entries"
