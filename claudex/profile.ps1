# Use the built-in high-contrast fallback in interactive PowerShell sessions in Warp.
# codex.exe still runs the original CLI directly. No changes to other terminals.
if ($env:TERM_PROGRAM -eq 'WarpTerminal' -and !$env:CODEX_THREAD_ID) {
    function global:codex {
        $frame = Join-Path $HOME '.codex\codex-frame\codex-frame.exe'
        $interactive = ($args.Count -eq 0 -or $args[0] -in @('resume','fork','agents','--no-alt-screen'))
        if ($MyInvocation.ExpectingInput) {
            $input | & codex.exe @args
        } elseif ($interactive -and ![Console]::IsOutputRedirected -and ![Console]::IsInputRedirected -and (Test-Path -LiteralPath $frame)) {
            & $frame @args
        } else {
            & codex.exe @args
        }
    }
}
