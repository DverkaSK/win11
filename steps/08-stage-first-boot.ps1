# Run on the OLD Windows. Puts first-boot\ (RUN-ME.bat + setup.ps1) together with apps.txt, Wi-Fi profiles,
# certificates and config.psd1 into Desktop\Migration of the new profile, and copies this repo to the target too.
. "$PSScriptRoot\..\lib\common.ps1"
$cfg = Get-WinConfig; $mig = "$($cfg.NewProfile)\Desktop\Migration"; $w = $cfg.WorkDir
New-Item -ItemType Directory -Force $mig | Out-Null
Copy-Item "$script:RepoRoot\first-boot\*" $mig -Recurse -Force   # obs\ too, with its git-ignored secrets.psd1
if ($cfg.Claudex) {
    $bundle = New-Item -ItemType Directory -Force (Join-Path $mig 'claudex')
    foreach ($file in 'install.ps1', 'profile.ps1', 'codex-frame.exe', 'LICENSE-Go.txt', 'LICENSE-x-sys.txt') {
        Copy-Item -LiteralPath "$script:RepoRoot\claudex\$file" -Destination $bundle.FullName -Force
    }
}
Copy-Item "$script:RepoRoot\config.psd1", "$script:RepoRoot\config.local.psd1" $mig -Force
foreach ($f in 'apps.txt', 'all-programs.txt', 'winget-apps.json', 'startup-old.txt') { if (Test-Path "$w\$f") { Copy-Item "$w\$f" $mig -Force } }
foreach ($d in 'wifi', 'certs') { if (Test-Path "$w\$d") { New-Item -ItemType Directory -Force "$mig\$d" | Out-Null; Copy-Item "$w\$d\*" "$mig\$d\" -Force } }
Get-ChildItem $mig -Recurse -File | ForEach-Object { '  ' + $_.FullName.Substring($mig.Length + 1) }

# This repo itself, so the next reinstall starts from the new system.
$repoDst = "$($cfg.NewProfile)\$($script:RepoRoot.Substring($cfg.OldProfile.Length).TrimStart('\'))"
if ($script:RepoRoot.StartsWith($cfg.OldProfile)) { robocopy $script:RepoRoot $repoDst /E /XJ /NFL /NDL /NJH /NJS | Out-Null; "repo copied to $repoDst" }
