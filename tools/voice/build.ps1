# Builds the plugin and puts the DLL into first-boot\vst\Voice.dll.
#   tools\voice\build.ps1
# Needs rustup with the stable-x86_64-pc-windows-gnu toolchain. That toolchain has no assembler, so the import libraries
# are made by llvm-dlltool from llvm-mingw (portable zip, downloaded to %LOCALAPPDATA%\llvm-mingw, nothing is installed).
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$kit = Join-Path $env:LOCALAPPDATA 'llvm-mingw'
$ver = '20261215'
$tool = Join-Path $kit "llvm-mingw-$ver-ucrt-x86_64\bin\llvm-dlltool.exe"
if (-not (Test-Path $tool)) {
    New-Item -ItemType Directory -Force $kit | Out-Null
    $zip = Join-Path $kit 'kit.zip'
    curl.exe -sSLf -o $zip "https://github.com/mstorsjo/llvm-mingw/releases/download/$ver/llvm-mingw-$ver-ucrt-x86_64.zip"
    if ($LASTEXITCODE) { throw 'llvm-mingw download failed' }
    Expand-Archive $zip $kit -Force; Remove-Item $zip
}
$env:RUSTFLAGS = "-C dlltool=$($tool.Replace('\', '/'))"
Push-Location $PSScriptRoot
try {
    cargo +stable-x86_64-pc-windows-gnu build --release --locked
    if ($LASTEXITCODE) { throw 'build failed' }
    Copy-Item target\release\voice.dll ..\..\first-boot\vst\Voice.dll -Force
} finally { Pop-Location }
