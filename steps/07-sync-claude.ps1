# Run on the OLD Windows as the LAST thing before switching (a running Claude session keeps writing to ~/.claude).
# Fresh copy of ~/.claude + ~/.claude.json to the target, re-keyed to the new profile path:
# project folders C--Users-<Old>-* -> C--Users-<New>-*, and paths inside the JSON/JSONL/MD files.
. "$PSScriptRoot\..\lib\common.ps1"
$cfg = Get-WinConfig; $O = $cfg.OldUser; $N = $cfg.NewUser
$src = $cfg.OldProfile; $dstProf = $cfg.NewProfile; $dst = "$dstProf\.claude"

Remove-LongTree $dst
robocopy "$src\.claude" $dst /E /COPY:DAT /DCOPY:DAT /XJ /R:1 /W:1 /MT:16 /NP /NFL /NDL /NJH /NJS | Out-Null
if ($LASTEXITCODE -ge 8) { throw "copy failed ($LASTEXITCODE)" }
Copy-Item "$src\.claude.json" "$dstProf\.claude.json" -Force

$renamed = 0
Get-ChildItem "$dst\projects" -Directory | Where-Object Name -match "^C--Users-$([regex]::Escape($O))(-|$)" | ForEach-Object {
    $nn = $_.Name -replace "^C--Users-$([regex]::Escape($O))", "C--Users-$N"
    if (Test-Path "$dst\projects\$nn") { robocopy $_.FullName "$dst\projects\$nn" /E /NFL /NDL /NJH /NJS | Out-Null; Remove-LongTree $_.FullName } else { Rename-Item $_.FullName $nn }
    $renamed++ }
"project dirs renamed: $renamed"

$e = [regex]::Escape($O)
# regex -> literal replacement; the backslash forms are: double-escaped (JSON in JSON), JSON-escaped, plain
$pairs = @(
    @("C:\\\\\\\\Users\\\\\\\\$e", "C:\\\\Users\\\\$N"),
    @("C:\\\\Users\\\\$e", "C:\\Users\\$N"),
    @("C:\\Users\\$e", "C:\Users\$N"),
    @("C:/Users/$e", "C:/Users/$N"),
    @("/c/Users/$e", "/c/Users/$N"),
    @("C--Users-$e", "C--Users-$N")
)
$utf8 = New-Object Text.UTF8Encoding($false); $changed = 0
$targets = @(Get-ChildItem $dst -Recurse -File -Include *.jsonl, *.json, *.md, *.txt | Where-Object Length -lt 200MB) + @(Get-Item "$dstProf\.claude.json")
foreach ($f in $targets) {
    $t = [IO.File]::ReadAllText($f.FullName, $utf8); $o = $t
    foreach ($p in $pairs) { $t = [regex]::Replace($t, '(?i)' + $p[0] + '(?=[\\/"\-\s:;,.''`)\]}]|$)', $p[1].Replace('$', '$$')) }
    if ($t -ne $o) { [IO.File]::WriteAllText($f.FullName, $t, $utf8); $changed++ }
}
"files rewritten: $changed of $($targets.Count)"
