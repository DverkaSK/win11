# Run in the target user's session. No credentials or machine-specific paths in the bundle.
[CmdletBinding()]
param(
    [string]$UserRoot = $HOME,
    [string]$Documents = [Environment]::GetFolderPath('MyDocuments'),
    [string]$LocalDir = $env:LOCALAPPDATA,
    [switch]$StatusOnly
)
$ErrorActionPreference = 'Stop'
$codexDir = Join-Path $UserRoot '.codex'
$launcherDir = Join-Path $codexDir 'claudex'
$nl = [Environment]::NewLine

# Preserve the original BOM and line endings, and avoid rewriting unchanged files.
function Update-ClaudexFile([string]$Path, [scriptblock]$Edit) {
    $old = ''
    $encoding = [Text.UTF8Encoding]::new($false, $true)
    if (Test-Path -LiteralPath $Path) {
        $reader = [IO.StreamReader]::new($Path, $encoding, $true)
        try { $old = $reader.ReadToEnd(); $encoding = $reader.CurrentEncoding }
        finally { $reader.Dispose() }
    }
    $new = & $Edit $old
    if ($old -ceq $new) { return }
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
    $temp = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        [IO.File]::WriteAllText($temp, $new, $encoding)
        if ([IO.File]::Exists($Path)) { [IO.File]::Replace($temp, $Path, "$Path.claudex.bak") }
        else { [IO.File]::Move($temp, $Path) }
    } finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
}

Update-ClaudexFile (Join-Path $codexDir 'config.toml') {
    param($text)
    $eol = if ($text.Contains([char]10) -and !$text.Contains([char]13)) { [string][char]10 } else { $nl }
    $header = [regex]::Match($text, '(?m)^[ \t]*\[tui\][ \t]*(?:#.*)?\r?$')
    $line = 'status_line = ["permissions", "approval-mode", "model-with-reasoning", "current-dir"]'
    if (!$header.Success) {
        if ($text -match '(?m)^[ \t]*tui(?:\s*=|\.)') { throw 'Inline tui config: add permissions and approval-mode via /statusline.' }
        $gap = if ($text.Length) { $eol + $eol } else { '' }
        return $text + $gap + '[tui]' + $eol + $line + $eol
    }
    $at = $header.Index + $header.Length
    if ($at -lt $text.Length -and $text[$at] -eq [char]10) { $at++ }
    $tail = $text.Substring($at)
    # A new TOML table begins with a name, unlike a continued string array.
    $section = ($tail -split '(?m)^[ \t]*\[{1,2}[A-Za-z_"'']',2)[0]
    $key = [regex]::Match($section,'(?m)^[ \t]*status_line[ \t]*=[ \t]*')
    if (!$key.Success) {
        if ($at -eq $text.Length -and !$text.EndsWith([char]10)) { return $text + $eol + $line + $eol }
        return $text.Insert($at, $line + $eol)
    }
    $idx = $key.Index + $key.Length
    $array = [regex]::Match($section.Substring($idx), '(?s)^\[(.*?)\]')
    if (!$array.Success) { throw 'Unexpected tui.status_line. Configure it via /statusline.' }
    # Migrate the previous default without changing custom status layouts.
    if ($array.Value -ceq '["permissions", "approval-mode", "model-with-reasoning", "current-dir", "thread-name"]') {
        return $text.Remove($at + $key.Index, $key.Length + $array.Length).Insert($at + $key.Index, $line)
    }
    $items = $array.Groups[1].Value -replace '(?m)#.*$', ''
    $missing = @()
    if ($items -notmatch '["'']permissions["'']') { $missing += '"permissions"' }
    if ($items -notmatch '["'']approval(-mode)?["'']') { $missing += '"approval-mode"' }
    if (!$missing.Count) { return $text }
    $prefix = $missing -join ', '
    if ($items.Trim()) { $prefix += ', ' }
    return $text.Insert($at + $idx + 1, $prefix)
}
if ($StatusOnly) { return }

[void][IO.Directory]::CreateDirectory($launcherDir)
# Build once on install with the .NET Framework compiler included with Windows.
# No compiler, launcher process or Go installation is required at session startup.
$dll = Join-Path $launcherDir 'Claudex.dll'
$cs = Join-Path $PSScriptRoot 'Claudex.cs'
$installedCs = Join-Path $launcherDir 'Claudex.cs'
if (!(Test-Path -LiteralPath $dll) -or !(Test-Path -LiteralPath $installedCs) -or
    (Get-FileHash -LiteralPath $cs).Hash -ne (Get-FileHash -LiteralPath $installedCs).Hash) {
    $compiler = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    $build = Join-Path $launcherDir ([guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($build)
    $built = Join-Path $build 'Claudex.dll'
    try {
        & $compiler /nologo /target:library /optimize+ "/out:$built" $cs
        if ($LASTEXITCODE -ne 0) { throw 'Claudex compilation failed' }
        if ([IO.File]::Exists($dll)) { [IO.File]::Replace($built, $dll, "$dll.claudex.bak") }
        else { [IO.File]::Move($built, $dll) }
        Copy-Item -LiteralPath $cs -Destination $installedCs -Force
    } finally {
        if ([IO.File]::Exists($built)) { [IO.File]::Delete($built) }
        [IO.Directory]::Delete($build)
    }
}
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'start.ps1') -Destination $launcherDir -Force

$hook = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'profile.ps1')).Trim()
foreach ($shell in 'WindowsPowerShell','PowerShell') {
    Update-ClaudexFile (Join-Path $Documents "$shell\Microsoft.PowerShell_profile.ps1") {
        param($text)
        if ($text.Replace([string][char]13,'').Contains($hook.Replace([string][char]13,''))) { return $text }
        $begin = '# >>> win11/claudex >>>'
        $end = '# <<< win11/claudex <<<'
        $block = $begin + $nl + $hook + $nl + $end
        if ($text.Contains($begin)) {
            $start = $text.IndexOf($begin)
            $stop = $text.IndexOf($end, $start)
            if ($stop -lt 0) { throw "Incomplete claudex block in $shell profile" }
            return $text.Remove($start, $stop + $end.Length - $start).Insert($start,$block)
        }
        # Match only the exact old unmarked hook. Keep unrelated user functions intact.
        $newPath = '.codex\claudex\start.ps1'
        $guard = '        $interactive = ($args.Count -eq 0 -or $args[0] -in @(''resume'',''fork'',''agents'',''--no-alt-screen''))'
        $anchor = '        if ($MyInvocation.ExpectingInput)'
        $legacy = $hook.Replace($anchor, $guard + $nl + $anchor).Replace('elseif (!', 'elseif ($interactive -and !')
        foreach ($oldPath in '.codex\codex-frame\codex-frame.exe', '.codex\claudex\claudex.exe', $newPath) {
            $pattern = [regex]::Escape($legacy.Replace($newPath,$oldPath).Replace([string][char]13,'')).Replace('\n','\r?\n')
            $match = [regex]::Match($text, $pattern)
            if ($match.Success) {
                return $text.Remove($match.Index, $match.Length).Insert($match.Index, $block)
            }
        }
        if ($text -match '(?im)^\s*function\s+(?:global:)?codex\s*[{(]') { throw "Existing codex function in $shell profile. Merge profile.ps1 manually." }
        $gap = if ($text.Length) { $nl } else { '' }
        return $text + $gap + $block + $nl
    }
}

Update-ClaudexFile (Join-Path $LocalDir 'warp\Warp\config\keybindings.yaml') {
    param($text)
    $line = "'terminal:alternate_terminal_paste': 'none'"
    $binding = [regex]::Match($text,'(?m)^["'']?terminal:alternate_terminal_paste["'']?:[^\r\n]*')
    if ($binding.Success) { return $text.Remove($binding.Index,$binding.Length).Insert($binding.Index,$line) }
    if ($text.Trim() -eq '{}') { return $line + $nl }
    $gap = if ($text.Length -and !$text.EndsWith([char]10)) { $nl } else { '' }
    return $text + $gap + $line + $nl
}
Write-Host 'Claudex: PowerShell host, permission indicators and Ctrl+V configured. Restart Warp.'
