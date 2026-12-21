# Make default apps (file types and link protocols) on the NEW (live) Windows match the OLD system, read from its disk.
# Run elevated with the old system partition mounted, e.g. -OldRoot O:   Without -Apply it only reports.
# Why a policy: UserChoice keys are signed (hash of user SID, time, ProgId; on 24H2+ also UserChoiceLatest), and the UCPD
# driver blocks direct writes for http/https/.pdf, so copied or hand-written values are reset by Windows. The supported way is
# the "default associations configuration" policy: an XML that Windows applies itself at sign-in, writing valid hashes.
# The policy re-applies at every sign-in, so -Apply also registers a one-shot task that removes it 3 minutes after the next
# sign-in: the choices stay, and later changes in Settings are not reverted (if default-browser.ps1 ran, the policy goes
# back to its browser XML instead).
# ProgIds missing here: when the old user had defined them itself (Applications\<exe>, *_auto_file) and the program exists at the
# same path, they are recreated in HKLM\SOFTWARE\Classes; otherwise the app is not installed and the type is reported as skipped.
param([Parameter(Mandatory)][string]$OldRoot, [string]$OldUser, [switch]$Apply,
      [string]$XmlPath = "$env:ProgramData\win-migration\default-apps.xml")
$ErrorActionPreference = 'Continue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $OldUser) {
    foreach ($d in $here, (Split-Path $here)) { $f = Join-Path $d 'config.local.psd1'; if (Test-Path $f) { $OldUser = (Import-PowerShellDataFile $f).OldUser; break } }
}
if (-not $OldUser) { throw 'Give -OldUser (profile folder name on the old system)' }

reg load HKU\DAOLD "$OldRoot\Users\$OldUser\NTUSER.DAT" | Out-Null
reg load HKU\DAOLDCLS "$OldRoot\Users\$OldUser\AppData\Local\Microsoft\Windows\UsrClass.dat" | Out-Null
$rows = @()
try {
    foreach ($kind in 'ext', 'url') {
        $sub = if ($kind -eq 'ext') { 'Software\Microsoft\Windows\CurrentVersion\Explorer\FileExts' } else { 'Software\Microsoft\Windows\Shell\Associations\UrlAssociations' }
        $p = "Registry::HKEY_USERS\DAOLD\$sub"; if (-not (Test-Path $p)) { continue }
        foreach ($n in (Get-ChildItem $p).PSChildName) {
            $get = { param($b, $leaf) $q = "Registry::$b\$sub\$n\$leaf"; if (Test-Path -LiteralPath $q) { (Get-ItemProperty -LiteralPath $q).ProgId } }
            $old = & $get 'HKEY_USERS\DAOLD' 'UserChoiceLatest\ProgId'; if (-not $old) { $old = & $get 'HKEY_USERS\DAOLD' 'UserChoice' }
            if (-not $old) { continue }
            $new = & $get 'HKEY_CURRENT_USER' 'UserChoiceLatest\ProgId'; if (-not $new) { $new = & $get 'HKEY_CURRENT_USER' 'UserChoice' }
            $cmd = $null; $icon = $null
            foreach ($b in 'HKEY_USERS\DAOLDCLS', 'HKEY_USERS\DAOLD\Software\Classes') {
                $c = "Registry::$b\$old\shell\open\command"
                if (-not $cmd -and (Test-Path -LiteralPath $c)) { $cmd = (Get-Item -LiteralPath $c).GetValue('', $null, 'DoNotExpandEnvironmentNames') }
                $i = "Registry::$b\$old\DefaultIcon"
                if (-not $icon -and (Test-Path -LiteralPath $i)) { $icon = (Get-Item -LiteralPath $i).GetValue('', $null, 'DoNotExpandEnvironmentNames') }
            }
            $rows += [pscustomobject]@{ Kind = $kind; Name = $n; Old = $old; New = $new; Cmd = $cmd; Icon = $icon }
        }
    }
} finally {
    [gc]::Collect(); [gc]::WaitForPendingFinalizers(); Start-Sleep 1
    foreach ($h in 'HKU\DAOLDCLS', 'HKU\DAOLD') { reg unload $h 2>$null | Out-Null; if ($LASTEXITCODE) { Start-Sleep 2; [gc]::Collect(); reg unload $h | Out-Null } }
}

$todo = @(); $skipped = @(); $create = @{}
foreach ($r in ($rows | Where-Object { $_.Old -ne $_.New })) {
    if (Test-Path -LiteralPath "Registry::HKEY_CLASSES_ROOT\$($r.Old)") { $todo += $r; continue }
    $exe = if ($r.Cmd -match '^\s*"([^"]+)"|^\s*(\S+)') { [Environment]::ExpandEnvironmentVariables($(if ($Matches[1]) { $Matches[1] } else { $Matches[2] })) }
    if ($exe -and (Test-Path -LiteralPath $exe)) { $todo += $r; $create[$r.Old] = $r }
    else { $skipped += $r }
}
"--- Will set ($($todo.Count))"
$todo | Format-Table Kind, Name, Old, New -AutoSize | Out-String -Width 220
"--- ProgIds to recreate from the old user's definitions ($($create.Count))"
$create.Values | ForEach-Object { "$($_.Old) -> $($_.Cmd)" }
"--- Skipped, program not installed here ($($skipped.Count))"
$skipped | Format-Table Kind, Name, Old -AutoSize | Out-String -Width 220
if (-not $Apply -or -not $todo) { if (-not $Apply) { 'Report only. Rerun with -Apply.' }; return }

foreach ($r in $create.Values) {
    $base = "HKLM:\SOFTWARE\Classes\$($r.Old)"
    New-Item -Path "$base\shell\open\command" -Force | Out-Null
    Set-Item -LiteralPath "$base\shell\open\command" -Value $r.Cmd
    if ($r.Icon) { New-Item -Path "$base\DefaultIcon" -Force | Out-Null; Set-Item -LiteralPath "$base\DefaultIcon" -Value $r.Icon }
    "created $base"
}
$x = New-Object System.Xml.XmlDocument
$root = $x.AppendChild($x.CreateElement('DefaultAssociations'))
foreach ($r in $todo) {
    $e = $x.CreateElement('Association')
    $e.SetAttribute('Identifier', $r.Name); $e.SetAttribute('ProgId', $r.Old)
    $e.SetAttribute('ApplicationName', ($r.Old -replace '^Applications\\', '' -replace '[-.].*$', ''))
    [void]$root.AppendChild($e)
}
# default-browser.ps1 keeps its own policy XML: its entries win here too, and the cleanup below puts it back.
$browserXml = "$env:ProgramData\win-migration\default-browser.xml"
if (Test-Path $browserXml) {
    foreach ($b in ([xml](Get-Content $browserXml -Raw)).DefaultAssociations.Association) {
        foreach ($e in @($root.ChildNodes | Where-Object { $_.Identifier -eq $b.Identifier })) { [void]$root.RemoveChild($e) }
        [void]$root.AppendChild($x.ImportNode($b, $true))
    }
}
New-Item -ItemType Directory -Force (Split-Path $XmlPath) | Out-Null
$x.Save($XmlPath)
$pol = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System'
if (-not (Test-Path $pol)) { New-Item $pol -Force | Out-Null }
Set-ItemProperty $pol -Name DefaultAssociationsConfiguration -Value $XmlPath -Type String
"policy set: $XmlPath"

# One-shot cleanup after the next sign-in, so the policy does not keep forcing these choices.
$name = 'win-migration-default-apps-cleanup'
$cmd = "if (Test-Path '$browserXml') { Set-ItemProperty '$pol' -Name DefaultAssociationsConfiguration -Value '$browserXml' } else { Remove-ItemProperty '$pol' -Name DefaultAssociationsConfiguration -ErrorAction SilentlyContinue }; Unregister-ScheduledTask -TaskName '$name' -Confirm:`$false"
$act = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -WindowStyle Hidden -Command `"$cmd`""
$trg = New-ScheduledTaskTrigger -AtLogOn; $trg.Delay = 'PT3M'
Register-ScheduledTask -TaskName $name -Action $act -Trigger $trg -User 'SYSTEM' -RunLevel Highest -Force | Out-Null
"cleanup task registered: $name (removes the policy 3 min after the next sign-in)"
'Done. Sign out and back in (or reboot) to apply.'
