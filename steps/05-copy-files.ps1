# Run on the OLD Windows after 04. Copies the profile and selected AppData/root folders to the target,
# parks big stuff (Minecraft) on the HDD, and restores files that could not be read (bad sectors) from git when possible.
# Re-runnable: robocopy only copies what changed.
param([switch]$SkipProfile, [switch]$SkipAppData, [switch]$SkipRoot, [switch]$SkipPark)
. "$PSScriptRoot\..\lib\common.ps1"
Assert-Admin
$cfg = Get-WinConfig; $src = $cfg.OldProfile; $dst = $cfg.NewProfile; $R = $cfg.TargetRoot
$log = "$($cfg.WorkDir)\copy-$(Get-Date -Format 'yyyyMMdd-HHmm').log"
if (-not (Test-Path $dst)) { throw "$dst missing - run 04-rename-profile first" }
$parkFull = $cfg.ParkPaths | ForEach-Object { "$src\$_" }

if (-not $SkipProfile) {
    $xd = @($cfg.ProfileExcludeDirs | ForEach-Object { "$src\$_" }) + $parkFull
    $ec = Invoke-Robo $src $dst $log (@('/XD') + $xd + @('/XF') + $cfg.ProfileExcludeFiles); "profile -> exit $ec"
}
if (-not $SkipAppData) {
    $xd = @($cfg.RoamingExclude | ForEach-Object { "$src\AppData\Roaming\$_" }) + $parkFull
    "Roaming -> exit $(Invoke-Robo "$src\AppData\Roaming" "$dst\AppData\Roaming" $log (@('/XD') + $xd))"
    foreach ($d in $cfg.LocalInclude) { if (Test-Path "$src\AppData\Local\$d") { "Local\$d -> exit $(Invoke-Robo "$src\AppData\Local\$d" "$dst\AppData\Local\$d" $log (@('/XD') + $parkFull))" } }
    foreach ($d in $cfg.LocalLowInclude) { if (Test-Path "$src\AppData\LocalLow\$d") { "LocalLow\$d -> exit $(Invoke-Robo "$src\AppData\LocalLow\$d" "$dst\AppData\LocalLow\$d" $log)" } }
    foreach ($d in $cfg.MicrosoftDirs) { if (Test-Path "$src\AppData\$d") { "$d -> exit $(Invoke-Robo "$src\AppData\$d" "$dst\AppData\$d" $log)" } }
    # Start menu pins (Win11)
    $sm = 'AppData\Local\Packages\Microsoft.Windows.StartMenuExperienceHost_cw5n1h2txyewy\LocalState'
    foreach ($f in 'start2.bin', 'start.bin') { if (Test-Path "$src\$sm\$f") { New-Item -ItemType Directory -Force "$dst\$sm" | Out-Null; Copy-Item "$src\$sm\$f" "$dst\$sm\$f" -Force } }
}
if (-not $SkipRoot) {
    foreach ($d in $cfg.RootDirs) { if (Test-Path "C:\$d") { "C:\$d -> exit $(Invoke-Robo "C:\$d" "$R\$d" $log)" } }
    foreach ($d in $cfg.WindowsDirs) { if (Test-Path "C:\Windows\$d") { "Windows\$d -> exit $(Invoke-Robo "C:\Windows\$d" "$R\Windows\$d" $log)" } }
}
if (-not $SkipPark) {
    foreach ($p in $cfg.ParkPaths) { if (Test-Path "$src\$p") { "park $p -> exit $(Invoke-Robo "$src\$p" (Join-Path $cfg.ParkDir ($p -replace '^AppData\\')) $log)" } }
}

# Read failures: try to restore each from its git repo (HEAD), list the rest.
$fails = Select-String -Path $log -Pattern 'ERROR \d+ \(0x[0-9A-F]+\) Copying File (.+)$' | ForEach-Object { $_.Matches[0].Groups[1].Value.Trim() } | Sort-Object -Unique
"unreadable files: $($fails.Count)"
foreach ($f in $fails) {
    $rel = $f.Substring($src.Length).TrimStart('\'); $target = "$dst\$rel"
    $dir = Split-Path $f; $repo = $null
    while ($dir -and $dir.Length -gt $src.Length) { if (Test-Path "$dir\.git") { $repo = $dir; break }; $dir = Split-Path $dir }
    $restored = $false
    if ($repo) {
        $newRepo = "$dst\$($repo.Substring($src.Length).TrimStart('\'))"; $inRepo = $f.Substring($repo.Length + 1) -replace '\\', '/'
        if (git -C $repo ls-files -- $inRepo) { git -c safe.directory=* -C $newRepo checkout HEAD -- $inRepo 2>$null; $restored = ($LASTEXITCODE -eq 0) }
    }
    "  {0} {1}" -f $(if ($restored) { '[restored from git]' } else { '[LOST]             ' }), $f
}
"log: $log"
