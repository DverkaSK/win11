# Smoke test without running the elevated Windows setup or touching the live profile.
$ErrorActionPreference = 'Stop'
$root = Join-Path ([IO.Path]::GetTempPath()) ('claudex-test-' + [guid]::NewGuid().ToString('N'))
$paths = @{ UserRoot = $root; Documents = "$root\Documents"; LocalDir = "$root\Local" }
$install = Join-Path $PSScriptRoot 'install.ps1'
$toml = "$root\.codex\config.toml"
$yaml = "$root\Local\warp\Warp\config\keybindings.yaml"
$ps5 = "$root\Documents\WindowsPowerShell\Microsoft.PowerShell_profile.ps1"
$ps7 = "$root\Documents\PowerShell\Microsoft.PowerShell_profile.ps1"
$files = @($toml, $yaml, $ps5, $ps7, "$root\.codex\codex-frame\codex-frame.exe")
try {
    & $install @paths
    if ((Get-Content $toml -Raw) -notmatch '"permissions", "approval-mode"') { throw 'Indicators missing' }
    $clean = Get-Content $toml -Raw
    if ($clean -match 'thread-name') { throw 'Thread title visible on fresh install' }
    $clean.Replace('"current-dir"]', '"current-dir", "thread-name"]') | Set-Content $toml -Encoding UTF8 -NoNewline
    & $install @paths -StatusOnly
    if ((Get-Content $toml -Raw) -cne $clean) { throw 'Old default layout was not updated' }
    $first = (Get-FileHash -LiteralPath $files).Hash
    & $install @paths
    if (Compare-Object $first (Get-FileHash -LiteralPath $files).Hash) { throw 'Repeat install changed files' }

    # Simulate files copied by migration, including an old, unmarked profile.
    Copy-Item -LiteralPath "$PSScriptRoot\profile.ps1" -Destination $ps5 -Force
    '# keep this' | Set-Content $ps7 -Encoding UTF8
    'terminal:copy: ctrl-c', 'terminal:alternate_terminal_paste: ctrl-v' | Set-Content $yaml -Encoding UTF8
    '[tui]', 'status_line = [', ' "git-branch", "approval-mode",', ']', '[other]', 'value = 1' | Set-Content $toml -Encoding UTF8
    & $install @paths
    if ((Get-FileHash $ps5).Hash -ne (Get-FileHash "$PSScriptRoot\profile.ps1").Hash) { throw 'Duplicate profile function' }
    if ((Get-Content $ps7 -Raw) -notmatch '(?s)# keep this.*function global:codex') { throw 'Profile merge failed' }
    if ((Get-Content $yaml -Raw) -notmatch "(?s)terminal:copy: ctrl-c.*alternate_terminal_paste': 'none'") { throw 'Warp merge failed' }
    if ((Get-Content $toml -Raw) -notmatch '(?s)"permissions".*"git-branch".*"approval-mode".*value = 1') { throw 'TOML merge failed' }
    'Claudex smoke test passed.'
} finally {
    # Delete only known outputs of this test.
    foreach ($file in $files) {
        foreach ($path in $file, "$file.claudex.bak") {
            if ([IO.File]::Exists($path)) { [IO.File]::Delete($path) }
        }
    }
    if (Test-Path -LiteralPath $root) {
        Get-ChildItem -LiteralPath $root -Directory -Recurse -Force | Sort-Object -Descending { $_.FullName.Length } |
            ForEach-Object { [IO.Directory]::Delete($_.FullName) }
        [IO.Directory]::Delete($root)
    }
}
