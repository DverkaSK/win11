# Make the desktop look exactly like on the OLD system: the same items, at the same places, nothing else.
# Run elevated (the Public desktop and the old hive need it) with the old system partition mounted, e.g. -OldRoot O:
# Without -Apply it only reports. Nothing is deleted:
#  - items that were not on the old desktop (installer shortcuts, folders) are moved to <ParkDir>, keeping user/public apart;
#  - old shortcuts missing here are copied back when their target exists here (others are reported: app not installed);
#  - an old shortcut whose target is gone but a newer version is here (Blender 5.2 -> Blender 5.3) is replaced by the new
#    one, and the new name takes the old one's place in the layout;
#  - the icon layout (positions, size, sort, arrange flags: HKCU\...\Shell\Bags\1\Desktop) is copied from the old user, then
#    Explorer is restarted (Windows restarts it by itself) so it does not overwrite the layout with the current one.
# Desktop icons (This PC, Recycle Bin, user folder) are compared and copied too.
param([Parameter(Mandatory)][string]$OldRoot, [string]$OldUser, [switch]$Apply,
      [string]$ParkDir = (Join-Path ([Environment]::GetFolderPath('MyDocuments')) "Desktop-removed-$(Get-Date -Format yyyyMMdd-HHmm)"))
$ErrorActionPreference = 'Continue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $OldUser) {
    foreach ($d in $here, (Split-Path $here)) { $f = Join-Path $d 'config.local.psd1'; if (Test-Path $f) { $OldUser = (Import-PowerShellDataFile $f).OldUser; break } }
}
if (-not $OldUser) { throw 'Give -OldUser (profile folder name on the old system)' }

$sides = @(
    @{ Name = 'user'; Old = "$OldRoot\Users\$OldUser\Desktop"; New = [Environment]::GetFolderPath('Desktop') }
    @{ Name = 'public'; Old = "$OldRoot\Users\Public\Desktop"; New = [Environment]::GetFolderPath('CommonDesktopDirectory') }
)
$sh = New-Object -ComObject WScript.Shell
function Get-Target([string]$path) {
    if ($path -like '*.lnk') { $t = $sh.CreateShortcut($path).TargetPath; if ($t) { return $t } }
    $null   # .url and others: no local target to check
}
function Test-Alive([string]$path) { $t = Get-Target $path; (-not $t) -or (Test-Path -LiteralPath $t) }
function Get-Base([string]$name) { ([IO.Path]::GetFileNameWithoutExtension($name) -replace '[\s_-]*v?[\d.]+$', '').Trim() }

$plan = @()   # Action, Side, Name, Detail
foreach ($s in $sides) {
    $old = @(Get-ChildItem -LiteralPath $s.Old -Force -ErrorAction SilentlyContinue | Where-Object Name -ne 'desktop.ini')
    $new = @(Get-ChildItem -LiteralPath $s.New -Force -ErrorAction SilentlyContinue | Where-Object Name -ne 'desktop.ini')
    $oldNames = $old.Name; $newNames = $new.Name
    $replacedBy = @{}
    foreach ($o in $old) {
        $n = $new | Where-Object Name -eq $o.Name
        $isLink = $o.Extension -in '.lnk', '.url'
        if ($n -and (-not $isLink -or (Test-Alive $n.FullName))) { continue }
        # Gone or dead here: look for a newer version among the new extras with the same base name
        $cand = $new | Where-Object { $_.Name -notin $oldNames -and $_.Extension -eq $o.Extension -and (Get-Base $_.Name) -eq (Get-Base $o.Name) -and (Test-Alive $_.FullName) } | Select-Object -First 1
        if ($cand) { $plan += [pscustomobject]@{ Action = 'replace'; Side = $s.Name; Name = $o.Name; Detail = $cand.Name; Dir = $s.New }; $replacedBy[$cand.Name] = $o.Name; continue }
        if (-not $isLink) { $plan += [pscustomobject]@{ Action = 'missing'; Side = $s.Name; Name = $o.Name; Detail = 'not a shortcut, copy it yourself if needed'; Dir = $s.New }; continue }
        $t = Get-Target $o.FullName
        if ((-not $t) -or (Test-Path -LiteralPath $t)) { $plan += [pscustomobject]@{ Action = 'restore'; Side = $s.Name; Name = $o.Name; Detail = $o.FullName; Dir = $s.New } }
        else { $plan += [pscustomobject]@{ Action = 'missing'; Side = $s.Name; Name = $o.Name; Detail = "app not installed: $t"; Dir = $s.New } }
    }
    foreach ($n in $new) {
        if ($n.Name -in $oldNames -or $replacedBy.ContainsKey($n.Name)) { continue }
        $plan += [pscustomobject]@{ Action = 'park'; Side = $s.Name; Name = $n.Name; Detail = $n.FullName; Dir = $s.New }
    }
}

# Old layout and desktop-icon settings
reg load HKU\DTOLD "$OldRoot\Users\$OldUser\NTUSER.DAT" | Out-Null
$bag = @{}; $hide = @{}
try {
    $p = 'Registry::HKEY_USERS\DTOLD\Software\Microsoft\Windows\Shell\Bags\1\Desktop'
    if (Test-Path $p) { $k = Get-Item $p; foreach ($n in $k.GetValueNames()) { $bag[$n] = @{ Value = $k.GetValue($n); Kind = $k.GetValueKind($n) } } }
    $p = 'Registry::HKEY_USERS\DTOLD\Software\Microsoft\Windows\CurrentVersion\Explorer\HideDesktopIcons\NewStartPanel'
    if (Test-Path $p) { $k = Get-Item $p; foreach ($n in $k.GetValueNames()) { $hide[$n] = $k.GetValue($n) } }
} finally {
    if ($k) { $k.Close(); $k = $null }   # an open key handle keeps the hive loaded
    [gc]::Collect(); [gc]::WaitForPendingFinalizers(); Start-Sleep 1
    reg unload HKU\DTOLD 2>$null | Out-Null; if ($LASTEXITCODE) { Start-Sleep 2; [gc]::Collect(); reg unload HKU\DTOLD | Out-Null }
}

$plan | Sort-Object Action, Side, Name | Format-Table Action, Side, Name, Detail -AutoSize | Out-String -Width 220
"old layout values: $($bag.Count) (IconLayouts $(if ($bag.IconLayouts) { "$($bag.IconLayouts.Value.Length) bytes" } else { 'absent' }))"
if (-not $Apply) { 'Report only. Rerun with -Apply.'; return }

foreach ($p in ($plan | Where-Object Action -eq 'park')) {
    $dst = Join-Path $ParkDir $p.Side; New-Item -ItemType Directory -Force $dst | Out-Null
    try { Move-Item -LiteralPath $p.Detail -Destination $dst -ErrorAction Stop; "moved away: $($p.Side)\$($p.Name)" } catch { "FAILED to move $($p.Name): $($_.Exception.Message)" }
}
foreach ($p in ($plan | Where-Object Action -eq 'replace')) {
    $dead = Join-Path $p.Dir $p.Name
    if (Test-Path -LiteralPath $dead) { $dst = Join-Path $ParkDir $p.Side; New-Item -ItemType Directory -Force $dst | Out-Null; Move-Item -LiteralPath $dead -Destination $dst }
    "replaced: $($p.Name) -> $($p.Detail)"
}
foreach ($p in ($plan | Where-Object Action -eq 'restore')) {
    try { Copy-Item -LiteralPath $p.Detail -Destination $p.Dir -ErrorAction Stop; "restored: $($p.Side)\$($p.Name)" } catch { "FAILED to restore $($p.Name): $($_.Exception.Message)" }
}

$np = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\HideDesktopIcons\NewStartPanel'
if ($hide.Count) { if (-not (Test-Path $np)) { New-Item $np -Force | Out-Null }; foreach ($n in $hide.Keys) { Set-ItemProperty $np -Name $n -Value $hide[$n] -Type DWord } }

if ($bag.Count) {
    Start-Sleep 3   # let Explorer finish reacting to the file moves before its layout is replaced
    if ($bag.IconLayouts) {
        # Same-length renames (Blender 5.2 -> 5.3) are patched in place in the layout blob, so the new item takes the old spot
        $blob = [byte[]]$bag.IconLayouts.Value
        $hex = [BitConverter]::ToString($blob)
        foreach ($p in ($plan | Where-Object Action -eq 'replace')) {
            if ($p.Name.Length -ne $p.Detail.Length) { "layout: $($p.Detail) will be placed automatically (name length differs)"; continue }
            $a = [BitConverter]::ToString([Text.Encoding]::Unicode.GetBytes($p.Name)); $b = [BitConverter]::ToString([Text.Encoding]::Unicode.GetBytes($p.Detail))
            if ($hex.Contains($a)) { $hex = $hex.Replace($a, $b); "layout: $($p.Detail) takes the place of $($p.Name)" }
        }
        $bag.IconLayouts.Value = [byte[]]($hex -split '-' | ForEach-Object { [Convert]::ToByte($_, 16) })
    }
    $bp = 'HKCU:\Software\Microsoft\Windows\Shell\Bags\1\Desktop'
    if (-not (Test-Path $bp)) { New-Item $bp -Force | Out-Null }
    foreach ($n in $bag.Keys) { New-ItemProperty -Path $bp -Name $n -Value $bag[$n].Value -PropertyType $bag[$n].Kind -Force | Out-Null }
    # Kill without letting Explorer save its current layout; Winlogon restarts the shell as the normal user.
    Stop-Process -Name explorer -Force
    $t = (Get-Date).AddSeconds(15); while (-not (Get-Process explorer -ErrorAction SilentlyContinue) -and (Get-Date) -lt $t) { Start-Sleep -Milliseconds 500 }
    if (Get-Process explorer -ErrorAction SilentlyContinue) { 'layout applied, Explorer restarted' } else { 'Explorer did not come back by itself: press Ctrl+Shift+Esc > Run new task > explorer' }
}
"moved items are in: $ParkDir"

