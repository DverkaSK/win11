# Mic lab: compare Equalizer APO chains for the microphone without anyone talking into it every time.
#
#   tools\mic-lab.ps1 -Record room  [-Seconds 20]   # raw mic (chain bypassed for that time) -> lab\room.wav
#   tools\mic-lab.ps1 -Record speech [-Seconds 20]  # the same, while someone talks: needed once
#   tools\mic-lab.ps1 [-Variants a.txt, b.txt]      # default: first-boot\mic-apo.txt and lab\variants\*.txt
#
# A test signal "6 s room noise + speech + the rest of the room noise" goes through Benchmark.exe from Equalizer APO,
# i.e. the very engine and plugins the mic uses (a "Device: MicLab" section is added to config.txt for that time;
# the live mic section is not touched), then through Opus like a Telegram voice message (24 kbit/s; -OpusKbps 0 = skip),
# and tools\mic-lab.py scores it with DNSMOS (Microsoft's P.835 model: voice / background / overall, 1..5) and measures
# level, peaks, the pauses, room tones, musical noise ("metal"), cut word starts, spectrum.
# --batchsize 480 = the 10 ms blocks of the live audio engine: with Benchmark's default (65536) DeepFilterNet lost its place
# at every block border and all scores were of broken sound.
# A variant may start with "# lab-pre: script.py args": test.wav goes through that Python script first (prototypes).
# Lab folder: %LOCALAPPDATA%\mic-lab (outputs are kept there to listen to). Needs Python with numpy and onnxruntime;
# NISQA, the score that matched the ear best, also needs torch, pandas and librosa.
param(
    [string]$Record,
    [int]$Seconds = 20,
    [string[]]$Variants,
    [int]$OpusKbps = 24,   # Telegram voice messages come out at about 25 kbit/s
    [string]$Lab = (Join-Path $env:LOCALAPPDATA 'mic-lab')
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$cfg = Import-PowerShellDataFile (Join-Path $repo 'config.psd1')
$device = $cfg.MicApo.Device
$apo = Join-Path $env:ProgramFiles 'EqualizerAPO'
$conf = Join-Path $apo 'config\config.txt'
$ff = (Get-Command ffmpeg -ErrorAction SilentlyContinue).Source
if (-not $ff) { $ff = Join-Path $env:LOCALAPPDATA 'ffcompress\ffmpeg.exe' }
if (-not (Test-Path $ff)) { throw 'ffmpeg not found (PATH or %LOCALAPPDATA%\ffcompress)' }
New-Item -ItemType Directory -Force $Lab, (Join-Path $Lab 'variants'), (Join-Path $Lab 'out') | Out-Null
$utf8bom = New-Object Text.UTF8Encoding $true

if ($Record) {
    # the DirectShow name of the mic is the full endpoint name, e.g. "Mikrofon (fifine Microphone)"
    $name = Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\Capture' | ForEach-Object {
        if ((Get-ItemProperty $_.PSPath).DeviceState -ne 1) { return }
        $pr = Get-ItemProperty "$($_.PSPath)\Properties"
        "$($pr.'{a45c254e-df1c-4efd-8020-67d146a850e0},2') ($($pr.'{b3f8fa53-0004-438e-9003-51a46e139bfc},6'))"
    } | Where-Object { $_ -like "*$device*" } | Select-Object -First 1
    if (-not $name) { throw "no active mic matching '$device'" }
    $live = [IO.File]::ReadAllText($conf)
    try {   # raw = the mic without the chain; Copy keeps both channels like the live chain does
        [IO.File]::WriteAllText($conf, "Device: $device`r`nCopy: R=L`r`n", $utf8bom); Start-Sleep -Milliseconds 800
        Write-Host "recording $Seconds s from '$name'..."
        & $ff -hide_banner -loglevel error -y -f dshow -audio_buffer_size 50 -i "audio=$name" -t $Seconds -ac 1 -ar 48000 (Join-Path $Lab "$Record.wav")
    } finally { [IO.File]::WriteAllText($conf, $live, $utf8bom) }
    Write-Host "-> $Lab\$Record.wav"
    return
}

foreach ($f in 'room.wav', 'speech.wav') {
    if (-not (Test-Path (Join-Path $Lab $f))) { throw "no $Lab\${f}: run with -Record $([IO.Path]::GetFileNameWithoutExtension($f)) first" }
}
if (-not $Variants) {
    $Variants = @(Join-Path $repo 'first-boot\mic-apo.txt') + @(Get-ChildItem (Join-Path $Lab 'variants') -Filter *.txt | ForEach-Object FullName)
}

$py = (Get-Command python -ErrorAction Stop).Source
& $py -I -c 'import numpy, onnxruntime' 2>$null
if ($LASTEXITCODE) { throw 'python needs numpy and onnxruntime: python -m pip install numpy onnxruntime' }
# DNSMOS model from github.com/microsoft/DNS-Challenge, fetched once
# (P.835 voice / background / overall, and P.808 as a second opinion; the latter needs librosa, else it is skipped)
$model = Join-Path $Lab 'dnsmos\sig_bak_ovr.onnx'
New-Item -ItemType Directory -Force (Split-Path $model) | Out-Null
foreach ($m in @(@('sig_bak_ovr.onnx', '269FBEBDB513AA23CDDFBB593542ECC540284A91849AC50516870E1AC78F6EDD'),
                 @('model_v8.onnx', '9246480C58567BC6AFFD4200938E77EEF49468C8BC7ED3776D109C07456F6E91'))) {
    $file = Join-Path (Split-Path $model) $m[0]
    if (Test-Path $file) { continue }
    curl.exe -sSLf -o $file "https://github.com/microsoft/DNS-Challenge/raw/master/DNSMOS/DNSMOS/$($m[0])"
    if ($LASTEXITCODE -or (Get-FileHash $file).Hash -ne $m[1]) {
        Remove-Item $file -ErrorAction SilentlyContinue; throw "DNSMOS model $($m[0]): download failed or the file changed"
    }
}
# NISQA (github.com/gabrielmittag/NISQA): the main score when torch, pandas and librosa are there, else skipped
$nisqa = Join-Path $Lab 'nisqa\NISQA-master'
& $py -I -c 'import torch, pandas, librosa' 2>$null
if ($LASTEXITCODE) { $nisqa = $null }
elseif (-not (Test-Path (Join-Path $nisqa 'weights\nisqa.tar'))) {
    $zip = Join-Path $Lab 'nisqa.zip'
    curl.exe -sSLf -o $zip 'https://github.com/gabrielmittag/NISQA/archive/refs/heads/master.zip'
    if ($LASTEXITCODE) { throw 'NISQA download failed' }
    Expand-Archive $zip (Join-Path $Lab 'nisqa') -Force; Remove-Item $zip
}

# test signal: room[0..6 s] + speech + room[6 s..], 48 kHz stereo 16-bit
$dur = { param($p) [double](& $py -I -c "import wave,sys; w=wave.open(sys.argv[1]); print(w.getnframes()/w.getframerate())" $p) }
$roomLen = & $dur (Join-Path $Lab 'room.wav'); $speechLen = & $dur (Join-Path $Lab 'speech.wav')
$test = Join-Path $Lab 'test.wav'
& $ff -hide_banner -loglevel error -y -i (Join-Path $Lab 'room.wav') -i (Join-Path $Lab 'speech.wav') -filter_complex `
    '[0]atrim=0:6,asetpts=PTS-STARTPTS[a];[0]atrim=6,asetpts=PTS-STARTPTS[c];[a][1][c]concat=n=3:v=0:a=1,aformat=sample_fmts=s16:channel_layouts=stereo:sample_rates=48000' $test
$pauses = @(@(0.2, 5.8), @((6 + $speechLen + 0.2), ($roomLen + $speechLen - 0.2)))

$live = [IO.File]::ReadAllText($conf)
$outputs = [ordered]@{ raw = $test }
try {
    [IO.File]::WriteAllText($conf, $live.TrimEnd() + "`r`n`r`n# mic lab (tools\mic-lab.ps1), removed when it ends`r`nDevice: MicLab`r`nInclude: miclab.txt`r`n", $utf8bom)
    foreach ($v in $Variants) {
        $n = [IO.Path]::GetFileNameWithoutExtension($v)
        Copy-Item $v (Join-Path $apo 'config\miclab.txt') -Force
        $o = Join-Path $Lab "out\$n.wav"
        $in = $test   # "# lab-pre: proto.py args" in a variant = run test.wav through a Python prototype first
        $pre = Select-String -Path $v -Pattern '^#\s*lab-pre:\s*(\S+)\s*(.*)$' | Select-Object -First 1
        if ($pre) {
            $in = Join-Path $Lab "out\$n.pre.wav"
            & $py -I $pre.Matches[0].Groups[1].Value $test $in @(-split $pre.Matches[0].Groups[2].Value)
            if ($LASTEXITCODE) { throw "lab-pre failed for $n" }
        }
        & (Join-Path $apo 'Benchmark.exe') -i $in -o $o --devicename MicLab --nopause --batchsize 480 | Out-Null
        if (-not (Test-Path $o)) { throw "Benchmark.exe made no output for $n" }
        $outputs[$n] = $o
        if ($OpusKbps) {   # what a Telegram voice message does to it
            $op = Join-Path $Lab "out\$n.opus.ogg"
            & $ff -hide_banner -loglevel error -y -i $o -ac 1 -c:a libopus -b:a "${OpusKbps}k" -application voip $op
            & $ff -hide_banner -loglevel error -y -i $op -ar 48000 -c:a pcm_s16le (Join-Path $Lab "out\$n.opus.wav")
            $outputs["$n+opus"] = Join-Path $Lab "out\$n.opus.wav"
        }
    }
} finally {
    [IO.File]::WriteAllText($conf, $live, $utf8bom)
    Remove-Item (Join-Path $apo 'config\miclab.txt') -ErrorAction SilentlyContinue
}
$spec = @{ raw = $test; pauses = $pauses; outputs = $outputs; dnsmos = $model; nisqa = $nisqa } | ConvertTo-Json -Compress -Depth 4
$specFile = Join-Path $Lab 'spec.json'; [IO.File]::WriteAllText($specFile, $spec)
& $py -I (Join-Path $PSScriptRoot 'mic-lab.py') "@$specFile"
Write-Host "outputs to listen to: $Lab\out"
