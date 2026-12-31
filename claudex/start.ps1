# Foreground Codex commands in Warp. Restore the shell environment on exit.
$ErrorActionPreference = 'Stop'
$bin = (Get-Command codex.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source
if (!$bin) { $bin = Join-Path $env:LOCALAPPDATA 'Programs\OpenAI\Codex\bin\codex.exe' }
if (!(Test-Path -LiteralPath $bin -PathType Leaf)) { throw 'Codex CLI is missing.' }

# Options can precede a subcommand. Forward all arguments unchanged.
function Test-ClaudexInteractive {
    $values = @('-c','--config','--enable','--disable','--remote','--remote-auth-token-env',
                '--env','-i','--image','-m','--model','--local-provider','-p','--profile',
                '-s','--sandbox','-C','--cd','--add-dir','-a','--ask-for-approval')
    for ($i = 0; $i -lt $args.Count; $i++) {
        $arg = [string]$args[$i]
        if ($arg -ceq '--') { return $true }
        if ($arg -cin @('-h','--help','-V','--version')) { return $false }
        if ($arg -cin $values) { $i++; continue }
        if ($arg.StartsWith('-')) { continue }
        return $arg -cnotin @('exec','e','review','login','logout','mcp','plugin','app-server',
            'remote-control','app','completion','update','doctor','sandbox','debug','queue',
            'archive','delete','migrate-rollouts','migrate-nfs-db','unarchive','exec-server','features','help')
    }
    return $true
}
if (!(Test-ClaudexInteractive @args)) {
    & $bin @args
    return
}

$dll = Join-Path $PSScriptRoot 'Claudex.dll'
if (!('Claudex.Terminal' -as [type])) {
    try { Add-Type -LiteralPath $dll }
    catch {
        Write-Warning "Claudex could not load, using Codex directly. $_"
        & $bin @args
        return
    }
}
$color = $env:COLORTERM
$term = $env:TERM
$noColor = $env:NO_COLOR
$forced = $env:FORCE_COLOR
try {
    $env:COLORTERM = 'truecolor'
    if (!$env:TERM -or $env:TERM -eq 'dumb') { $env:TERM = 'xterm-256color' }
    $env:NO_COLOR = $null
    $env:FORCE_COLOR = $null
    $global:LASTEXITCODE = [Claudex.Terminal]::new().Run($bin, [string[]]$args, $PWD.ProviderPath)
} finally {
    $env:COLORTERM = $color
    $env:TERM = $term
    $env:NO_COLOR = $noColor
    $env:FORCE_COLOR = $forced
}
