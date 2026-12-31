# Use the built-in high-contrast fallback in interactive PowerShell sessions in Warp.
# codex.exe still runs the original CLI directly. No changes to other terminals.
if ($env:TERM_PROGRAM -eq 'WarpTerminal' -and !$env:CODEX_THREAD_ID) {
    function global:codex {
        $frame = Join-Path $HOME '.codex\claudex\start.ps1'
        if ($MyInvocation.ExpectingInput) {
            $input | & codex.exe @args
        } elseif (![Console]::IsOutputRedirected -and ![Console]::IsInputRedirected -and (Test-Path -LiteralPath $frame)) {
            & $frame @args
        } else {
            & codex.exe @args
        }
    }
}
