# Builds Kikiyomu for Windows and zips it: .\build.ps1 [-Ffmpeg path\to\ffmpeg.exe] [-NoVoice] [-SkipCheck]
# Builds with the built-in voice. -NoVoice leaves it out (smaller, no libclang needed, but no voice without a server).
param(
  [string]$Ffmpeg = "tools\ffmpeg.exe",
  [switch]$NoVoice,
  [switch]$SkipCheck
)
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot
if (-not $SkipCheck) { & .\check-prereqs.ps1; if ($LASTEXITCODE) { exit 1 } }
if ($env:PATH -notlike "*$env:USERPROFILE\.cargo\bin*") { $env:PATH += ";$env:USERPROFILE\.cargo\bin" }
if (-not $env:LIBCLANG_PATH) { $env:LIBCLANG_PATH = 'C:\Program Files\LLVM\bin' }
New-Item -ItemType Directory -Force target\release\deps, target\debug\deps | Out-Null   # the voice library's build step copies DLLs there
$features = if ($NoVoice) { @() } else { @('--features', 'local-kokoro') }
cargo build --release -p kikiyomu @features
if ($LASTEXITCODE) { throw "cargo build failed" }
$out = "dist\Kikiyomu"
Remove-Item $out -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory $out -Force | Out-Null
Copy-Item target\release\kikiyomu.exe $out
Get-ChildItem target\release\*.dll -ErrorAction SilentlyContinue | Copy-Item -Destination $out
if (Test-Path $Ffmpeg) { Copy-Item $Ffmpeg "$out\ffmpeg.exe" }
else { Write-Warning "$Ffmpeg not found: audiobooks can't be made until ffmpeg.exe sits next to kikiyomu.exe." }
Compress-Archive "$out\*" dist\Kikiyomu-windows-x64.zip -Force
"Built dist\Kikiyomu-windows-x64.zip (and the program in dist\Kikiyomu\kikiyomu.exe)"
