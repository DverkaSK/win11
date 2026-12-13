# Delete every shortcut (.lnk, .url) from the user's and the Public desktop: only folders and real files stay.
# Run elevated (the Public desktop needs it). Called by setup.ps1 at the end when config CleanDesktop = $true,
# because installers keep dropping shortcuts there. Rerun it after installing more programs.
$dirs = [Environment]::GetFolderPath('Desktop'), [Environment]::GetFolderPath('CommonDesktopDirectory')
$n = 0
foreach ($d in $dirs) {
    Get-ChildItem -LiteralPath $d -File -Force -ErrorAction SilentlyContinue | Where-Object Extension -in '.lnk', '.url' | ForEach-Object {
        try { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction Stop; $n++; "deleted $($_.FullName)" }
        catch { "FAILED $($_.FullName): $($_.Exception.Message)" }
    }
}
"shortcuts deleted: $n"
