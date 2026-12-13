# Win11Debloat (github.com/Raphire/Win11Debloat) with the apps and switches from config.psd1 / config.local.psd1.
# Run elevated. setup.ps1 calls it; it can also be run on its own. A transcript goes to debloat-<time>.log next to it.
# Not via the official bootstrap (debloat.raphi.re): it asks api.github.com for the latest release, and the anonymous
# API limit (60/h per IP) is often used up behind a shared proxy/VPN IP -> "API rate limit exceeded" (2026-12-13).
# Here the release tag comes from the github.com/releases/latest redirect and the zip from github.com: no API calls.
param([string]$Tag)   # e.g. 2026.12.01; default: latest release
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$cfg = Import-PowerShellDataFile (Join-Path $here 'config.psd1')
$local = Join-Path $here 'config.local.psd1'
if (Test-Path $local) { $l = Import-PowerShellDataFile $local; foreach ($k in $l.Keys) { $cfg[$k] = $l[$k] } }

$log = Join-Path $here ('debloat-{0:yyyyMMdd-HHmm}.log' -f (Get-Date))
Start-Transcript $log | Out-Null
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $repo = 'https://github.com/Raphire/Win11Debloat'
    if (-not $Tag) {
        $req = [Net.WebRequest]::Create("$repo/releases/latest"); $req.Method = 'HEAD'; $req.AllowAutoRedirect = $false
        $resp = $req.GetResponse(); $Tag = ($resp.Headers['Location'] -split '/tag/')[-1]; $resp.Close()
        if (-not $Tag) { throw 'Could not resolve the latest Win11Debloat release' }
    }
    $work = Join-Path $env:TEMP 'Win11Debloat-run'
    if (Test-Path $work) { Remove-Item $work -Recurse -Force }
    New-Item -ItemType Directory $work | Out-Null
    $zip = Join-Path $work 'src.zip'
    Write-Host "Win11Debloat $Tag"
    Invoke-WebRequest "$repo/archive/refs/tags/$Tag.zip" -OutFile $zip -UseBasicParsing
    Expand-Archive $zip $work
    $ps1 = Get-ChildItem $work -Recurse -Filter Win11Debloat.ps1 | Select-Object -First 1 -ExpandProperty FullName
    if (-not $ps1) { throw "Win11Debloat.ps1 not found in $Tag" }

    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$ps1`"", '-Silent')
    if ($cfg.DebloatApps) { $argList += '-RemoveApps', '-Apps', "`"$($cfg.DebloatApps -join ',')`"" }
    $argList += $cfg.DebloatSwitches | ForEach-Object { "-$_" }
    Write-Host "powershell $($argList -join ' ')"
    $p = Start-Process powershell -ArgumentList $argList -Wait -PassThru -NoNewWindow
    Write-Host "Win11Debloat exit code $($p.ExitCode)"
    Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
} finally { Stop-Transcript | Out-Null }
