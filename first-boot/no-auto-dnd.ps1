# Turns off the automatic Do-not-disturb rules (config.psd1 -> NoAutoDnd) "when playing a game" and "when using an app
# in full-screen mode". With them on, a full-screen window (the Telegram photo/video viewer, the Lightshot dimmer) puts
# a bell next to the clock: the whole tray jumps 28 px left and back, and the BatteryHub mouse battery jumps with it.
# The rules live in a CloudStore blob that the notification service keeps in memory: writing the registry does not
# apply (checked), so this ticks the boxes in Settings through UI Automation, the way a user would.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
$A = [System.Windows.Automation.AutomationElement]
$T = [System.Windows.Automation.TreeScope]
$CT = [System.Windows.Automation.ControlType]
function Find-Desc($root, $ctl) { $root.FindAll($T::Descendants, (New-Object System.Windows.Automation.PropertyCondition($A::ControlTypeProperty, $ctl))) }

$rules = 'Во время игры|При использовании приложения в полноэкранном|When playing a game|When using an app in full.?screen'
$section = 'режим "Не беспокоить" автоматически|Turn on do not disturb automatically'

Start-Process 'ms-settings:notifications'
$win = $null
for ($i = 0; $i -lt 40 -and -not $win; $i++) {
    Start-Sleep -Milliseconds 500
    $win = $A::RootElement.FindAll($T::Children, (New-Object System.Windows.Automation.PropertyCondition($A::ClassNameProperty, 'ApplicationFrameWindow'))) |
        Where-Object { $_.Current.ProcessId -in (Get-Process SystemSettings, ApplicationFrameHost -ErrorAction SilentlyContinue).Id -or $_.Current.Name -match 'Настройки|Параметры|Settings' } |
        Select-Object -First 1
}
if (-not $win) { throw 'Settings did not open' }

$boxes = $null
for ($i = 0; $i -lt 20; $i++) {
    Start-Sleep -Milliseconds 500
    $boxes = @(Find-Desc $win $CT::CheckBox | Where-Object { $_.Current.Name -match $rules })
    if ($boxes.Count) { break }
    # the rules sit in a collapsed expander: its "show more" button follows the section title
    $all = @($win.FindAll($T::Descendants, [System.Windows.Automation.Condition]::TrueCondition))
    $gi = (0..($all.Count - 1) | Where-Object { $all[$_].Current.Name -match $section } | Select-Object -First 1)
    if ($null -ne $gi) {
        foreach ($e in $all[($gi + 1)..([Math]::Min($gi + 3, $all.Count - 1))]) {
            try { $e.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern).Expand(); break } catch { }
        }
    }
}
if (-not $boxes.Count) { throw 'Do-not-disturb rules not found in Settings' }
foreach ($cb in $boxes) {
    $tg = $cb.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
    if ($tg.Current.ToggleState -eq 'On') { $tg.Toggle(); Start-Sleep -Milliseconds 600 }
    Write-Host ("Do not disturb, automatic rule off: {0} ({1})" -f $cb.Current.Name, $tg.Current.ToggleState)
}
try { $win.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).Close() } catch { }
