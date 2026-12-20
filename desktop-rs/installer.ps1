# Builds the Windows installer: .\installer.ps1 [-OfflineModel] [-SkipCheck]
# The installer carries the program, the built-in voice libraries (the program cannot start without them) and Microsoft's
# Visual C++ runtime, and installs the WebView2 runtime when Windows lacks it. ffmpeg and the voice model are offered by the
# first-run screen. With -OfflineModel the installer carries them too (about 250 MB more), so nothing is downloaded.
param([switch]$OfflineModel, [string]$Ffmpeg = "tools\ffmpeg.exe", [switch]$SkipCheck)
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot
if (-not $SkipCheck) { & .\check-prereqs.ps1 -Installer; if ($LASTEXITCODE) { exit 1 } }
if ($env:PATH -notlike "*$env:USERPROFILE\.cargo\bin*") { $env:PATH += ";$env:USERPROFILE\.cargo\bin" }
if (-not $env:LIBCLANG_PATH) { $env:LIBCLANG_PATH = 'C:\Program Files\LLVM\bin' }
New-Item -ItemType Directory -Force target\release\deps, target\debug\deps | Out-Null
if ($OfflineModel -and -not (Test-Path $Ffmpeg)) { throw "$Ffmpeg not found. Put an ffmpeg.exe there (or pass -Ffmpeg)." }

cargo build --release -p kikiyomu --features local-kokoro            # also leaves the voice DLLs in target\release
if ($LASTEXITCODE) { throw "cargo build failed" }
$extra = "crates\app\bundle-extra"
Remove-Item $extra -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory $extra | Out-Null
Copy-Item target\release\*.dll $extra

$redist = "$extra\vc_redist.x64.exe"
Invoke-WebRequest https://aka.ms/vs/17/release/vc_redist.x64.exe -OutFile $redist
$sig = Get-AuthenticodeSignature $redist
if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'Microsoft Corporation') { throw "vc_redist.x64.exe is not signed by Microsoft ($($sig.Status))." }

if ($OfflineModel) {
  Copy-Item $Ffmpeg "$extra\ffmpeg.exe"
  # The link and checksum come from the same list the program uses.
  $model = (Get-Content crates\core\src\features.json -Raw | ConvertFrom-Json) | Where-Object id -eq 'kokoro'
  $src = $model.sources[0]
  $name = "kokoro-int8-multi-lang-v1_0.tar.bz2"
  Invoke-WebRequest $src.url -OutFile "$extra\$name"
  if ((Get-FileHash "$extra\$name" -Algorithm SHA256).Hash.ToLower() -ne $src.sha256) { throw "The model download is damaged." }
}

Push-Location crates\app
cargo tauri build --features local-kokoro
if ($LASTEXITCODE) { Pop-Location; throw "cargo tauri build failed" }
Pop-Location
New-Item -ItemType Directory dist -Force | Out-Null
Get-ChildItem target\release\bundle\nsis\*.exe | ForEach-Object { Copy-Item $_ "dist\$($_.Name)"; "Built dist\$($_.Name)" }
