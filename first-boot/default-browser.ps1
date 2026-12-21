# Makes one browser the default for web links and web files, for good (config.psd1 -> DefaultBrowser).
# UserChoice cannot be written directly: its hash is checked, UCPD blocks http/https/.pdf, and on 26H2 even Firefox's own
# "make default" left Edge in charge (its UserChoiceLatest entry was ignored, 2026-12-21). So this writes an XML for the
# "default associations configuration" policy: Windows applies it itself at every sign-in, with valid hashes. Unlike
# match-default-apps.ps1 the policy stays, so Edge or a Windows update cannot take the defaults back at the next sign-in.
# Edge also gets DefaultBrowserSettingEnabled = 0: it no longer asks to become the default.
# Effect: at the next sign-in. Live on a running system: Settings > Apps > Default apps > <browser> > "Set default",
# then the rows that still show another app (a picker per type).
param([string]$Browser, [string[]]$Types, [string]$XmlPath = "$env:ProgramData\win-migration\default-browser.xml")
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $Browser) {
    foreach ($d in $here, (Split-Path $here)) { $f = Join-Path $d 'config.psd1'; if (Test-Path $f) { $c = (Import-PowerShellDataFile $f).DefaultBrowser; break } }
    if (-not $c) { throw 'No DefaultBrowser in config.psd1; give -Browser and -Types' }
    $Browser = $c.Name; if (-not $Types) { $Types = $c.Types }
}

# The browser's registration (HKLM, written by its installer): key name like Firefox-308046B0AF4A39CB.
$client = Get-ChildItem 'HKLM:\SOFTWARE\Clients\StartMenuInternet' | Where-Object {
    $_.PSChildName -like "$Browser*" -or (Get-ItemProperty "$($_.PSPath)\Capabilities" -ErrorAction SilentlyContinue).ApplicationName -eq $Browser
} | Select-Object -First 1
if (-not $client) { throw "$Browser is not registered in HKLM\SOFTWARE\Clients\StartMenuInternet (not installed?)" }
$cap = "$($client.PSPath)\Capabilities"
$app = (Get-ItemProperty $cap).ApplicationName
if (-not $app) { $app = $Browser }
$map = @{}
foreach ($sub in 'URLAssociations', 'FileAssociations') {
    $k = Get-Item "$cap\$sub" -ErrorAction SilentlyContinue
    if ($k) { foreach ($n in $k.GetValueNames()) { $map[$n.ToLower()] = $k.GetValue($n) } }
}

$x = New-Object System.Xml.XmlDocument
$root = $x.AppendChild($x.CreateElement('DefaultAssociations'))
foreach ($t in $Types) {
    $prog = $map[$t.ToLower()]
    if (-not $prog) { Write-Host "  $t : $app does not register it, skipped" -ForegroundColor Yellow; continue }
    $e = $x.CreateElement('Association')
    $e.SetAttribute('Identifier', $t.ToLower()); $e.SetAttribute('ProgId', $prog); $e.SetAttribute('ApplicationName', $app)
    [void]$root.AppendChild($e)
    "  $t -> $prog"
}
New-Item -ItemType Directory -Force (Split-Path $XmlPath) | Out-Null
$x.Save($XmlPath)
$pol = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System'
if (-not (Test-Path $pol)) { New-Item $pol -Force | Out-Null }
Set-ItemProperty $pol -Name DefaultAssociationsConfiguration -Value $XmlPath -Type String

$edge = 'HKLM:\SOFTWARE\Policies\Microsoft\Edge'
if (-not (Test-Path $edge)) { New-Item $edge -Force | Out-Null }
Set-ItemProperty $edge -Name DefaultBrowserSettingEnabled -Value 0 -Type DWord
"Default browser: $app ($($client.PSChildName)), policy $XmlPath; applied at the next sign-in."
