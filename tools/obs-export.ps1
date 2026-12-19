# Save the OBS scene collections and profiles listed in ObsScenes (config.psd1) into first-boot\obs\, so the next
# system gets the same scenes; first-boot\obs-scenes.ps1 puts them back. Rerun after changing scenes in OBS, then commit.
#
# What is machine-specific is replaced with markers that obs-scenes.ps1 resolves on the target system:
#   audio device ids  -> @device:render:<name>@ / @device:capture:<name>@  (ids differ on every install)
#   monitor ids       -> @monitor:<EDID model, e.g. SAM77A6>@
#   the profile path  -> @home@ (C:\\Users\\<you>) / @home/@ (C:/Users/<you>)
#   tokens in URLs and the stream key -> @secret:<name>@, values go to first-boot\obs\secrets.psd1 (git-ignored)
# OBS keeps the current collection in memory and writes it on exit: close OBS or switch away from it first.
param([switch]$Force)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$cfg = Import-PowerShellDataFile (Join-Path $repo 'config.psd1')
$local = Join-Path $repo 'config.local.psd1'
if (Test-Path $local) { $l = Import-PowerShellDataFile $local; foreach ($k in $l.Keys) { $cfg[$k] = $l[$k] } }
$sel = $cfg.ObsScenes
if (-not $sel) { throw 'ObsScenes is not set in config.psd1' }

$obs = Join-Path $env:APPDATA 'obs-studio'
$out = Join-Path $repo 'first-boot\obs'
$userIni = Get-Content (Join-Path $obs 'user.ini') -Encoding UTF8
$current = ($userIni | Where-Object { $_ -like 'SceneCollection=*' } | Select-Object -First 1) -replace '^SceneCollection='
if ((Get-Process obs64 -ErrorAction SilentlyContinue) -and $current -in $sel.Collections -and -not $Force) {
    throw "OBS is running on collection '$current' and has unsaved state for it: close OBS or switch collections (or -Force)."
}

# Endpoint GUID -> name, all audio devices Windows has seen (old ones too).
$names = @{}
foreach ($kind in 'Render', 'Capture') {
    Get-ChildItem "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\$kind" | ForEach-Object {
        # full name as Windows shows it, "Mikrofon (fifine Microphone)": the first part alone is the same for many mics
        $pr = Get-ItemProperty "$($_.PSPath)\Properties"
        $n = $pr.'{a45c254e-df1c-4efd-8020-67d146a850e0},2'; $if = $pr.'{b3f8fa53-0004-438e-9003-51a46e139bfc},6'
        if ($n -and $if) { $n = "$n ($if)" }
        if ($n) { $names[$_.PSChildName.ToLower()] = $n }
    }
}
# The profile folder as OBS writes it, also through junctions to it (e.g. an old account name kept as a link).
$homes = @($env:USERPROFILE) + @(Get-ChildItem C:\Users -Directory -Force -ErrorAction SilentlyContinue |
    Where-Object { $_.LinkType -eq 'Junction' -and $_.Target -contains $env:USERPROFILE } | ForEach-Object FullName)

$secretsFile = Join-Path $out 'secrets.psd1'
$secrets = [ordered]@{}
if (Test-Path $secretsFile) { $s = Import-PowerShellDataFile $secretsFile; foreach ($k in $s.Keys) { $secrets[$k] = $s[$k] } }
$warn = New-Object System.Collections.Generic.List[string]

function Convert-Text([string]$t, [string]$what) {
    # audio devices
    $t = [regex]::Replace($t, '\{0\.0\.([01])\.00000000\}\.(\{[0-9a-fA-F-]{36}\})', {
        param($m)
        $n = $names[$m.Groups[2].Value.ToLower()]
        if (-not $n) { $warn.Add("$what : unknown audio device $($m.Value), left as is"); return $m.Value }
        '@device:' + $(if ($m.Groups[1].Value -eq '0') { 'render' } else { 'capture' }) + ":$n@"
    })
    # monitors: "\\\\?\\DISPLAY#SAM77A6#5&...#{e6f07b5f-...}" as it sits in JSON
    $t = [regex]::Replace($t, '\\\\\\\\\?\\\\DISPLAY#([^#"]+)#[^#"]+#\{[0-9a-fA-F-]+\}', { param($m) "@monitor:$($m.Groups[1].Value)@" })
    # profile path
    foreach ($h in $homes) {
        $t = $t.Replace(($h -replace '\\', '\\'), '@home@').Replace(($h -replace '\\', '/'), '@home/@')
    }
    # tokens in URLs
    $t = [regex]::Replace($t, '(?<pre>https?://(?<host>[^/"?]+)[^"?\s]*\?(?:[^"\s]*?&)?(?<key>token|key|secret|auth|password)=)(?<val>[^&"\\\s]+)', {
        param($m)
        $name = ($m.Groups['host'].Value -replace '^www\.') + '/' + $m.Groups['key'].Value
        $script:secrets[$name] = $m.Groups['val'].Value
        $m.Groups['pre'].Value + "@secret:$name@"
    })
    $t
}

function Save-Converted([string]$src, [string]$dst) {
    $bytes = [IO.File]::ReadAllBytes($src)
    $bom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
    $t = Convert-Text ([IO.File]::ReadAllText($src)) (Split-Path -Leaf $src)
    New-Item -ItemType Directory -Force (Split-Path -Parent $dst) | Out-Null
    [IO.File]::WriteAllText($dst, $t, (New-Object System.Text.UTF8Encoding $bom))
}

foreach ($c in $sel.Collections) {
    $f = Join-Path $obs "basic\scenes\$c.json"
    if (-not (Test-Path $f)) { $warn.Add("no scene collection $c"); continue }
    Save-Converted $f (Join-Path $out "scenes\$c.json")
    "collection $c"
}
foreach ($p in $sel.Profiles) {
    $dir = Join-Path $obs "basic\profiles\$p"
    if (-not (Test-Path $dir)) { $warn.Add("no profile $p"); continue }
    foreach ($f in 'basic.ini', 'streamEncoder.json', 'recordEncoder.json') {
        if (Test-Path "$dir\$f") { Save-Converted "$dir\$f" (Join-Path $out "profiles\$p\$f") }
    }
    if (Test-Path "$dir\service.json") {   # stream service; the key goes to secrets
        $svc = Get-Content "$dir\service.json" -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($svc.settings.key) { $secrets["$p/stream-key"] = $svc.settings.key; $svc.settings.key = "@secret:$p/stream-key@" }
        [IO.File]::WriteAllText((Join-Path $out "profiles\$p\service.json"), ($svc | ConvertTo-Json -Depth 10), (New-Object System.Text.UTF8Encoding $false))
    }
    "profile $p"
}
# Browser docks (Twitch chat etc.) from user.ini
$docks = ($userIni | Where-Object { $_ -like 'ExtraBrowserDocks=*' } | Select-Object -First 1) -replace '^ExtraBrowserDocks='
if ($docks) { [IO.File]::WriteAllText((Join-Path $out 'browser-docks.json'), (Convert-Text $docks 'user.ini'), (New-Object System.Text.UTF8Encoding $false)); 'browser docks' }

$lines = @('# OBS secrets for first-boot\obs-scenes.ps1, written by tools\obs-export.ps1. NOT in git (see .gitignore).', '@{')
foreach ($k in $secrets.Keys) { $lines += "    '$k' = '$($secrets[$k] -replace "'", "''")'" }
$lines += '}'
[IO.File]::WriteAllLines($secretsFile, $lines, (New-Object System.Text.UTF8Encoding $true))
"secrets: $($secrets.Keys -join ', ') -> $secretsFile"
$warn | ForEach-Object { Write-Host $_ -ForegroundColor Yellow }
