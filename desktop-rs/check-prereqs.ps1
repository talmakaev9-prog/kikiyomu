# Checks that this Windows computer can build Kikiyomu, and says exactly what to install when it cannot.
#   .\check-prereqs.ps1             what the program needs
#   .\check-prereqs.ps1 -Installer  also what the installer needs
# Exit code 0 means ready. Nothing is installed or changed.
param([switch]$Installer)
$cargoBin = "$env:USERPROFILE\.cargo\bin"
if ($env:PATH -notlike "*$cargoBin*") { $env:PATH += ";$cargoBin" }
$missing = 0
function Ok($what) { Write-Host "  ok       $what" -ForegroundColor Green }
function Lack($what, $fix) { $script:missing++; Write-Host "  MISSING  $what" -ForegroundColor Red; foreach ($l in $fix) { Write-Host "           $l" } }

Write-Host "Kikiyomu build prerequisites"

# Rust with the MSVC toolchain
$host_ = if (Get-Command rustc -ErrorAction SilentlyContinue) { (rustc -vV | Select-String '^host:').ToString() } else { '' }
if ($host_ -match 'msvc') { Ok "Rust ($($host_.Trim()))" }
elseif ($host_) { Lack "Rust is installed but not for MSVC ($($host_.Trim()))" @('rustup default stable-x86_64-pc-windows-msvc') }
else { Lack 'Rust' @('winget install Rustlang.Rustup', 'Then open a new terminal.') }

# Visual Studio Build Tools: the C++ compiler, CMake and ATL
$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$parts = [ordered]@{
  'C++ compiler and linker (MSVC)' = 'Microsoft.VisualStudio.Component.VC.Tools.x86.x64'
  'CMake tools for Windows'        = 'Microsoft.VisualStudio.Component.VC.CMake.Project'
}
$sdk = @('Microsoft.VisualStudio.Component.Windows11SDK.26100', 'Microsoft.VisualStudio.Component.Windows11SDK.22621', 'Microsoft.VisualStudio.Component.Windows10SDK.19041', 'Microsoft.VisualStudio.Component.Windows10SDK')
$vsFix = @('winget install Microsoft.VisualStudio.2022.BuildTools --override "--passive --wait --add Microsoft.VisualStudio.Workload.VCTools --includeRecommended --add Microsoft.VisualStudio.Component.VC.ATL --add Microsoft.VisualStudio.Component.VC.CMake.Project"',
  'Already installed? Open Visual Studio Installer, Modify, and tick "Desktop development with C++" and its optional "C++ ATL" and "C++ CMake tools".')
if (-not (Test-Path $vswhere)) { Lack 'Visual Studio Build Tools' $vsFix }
else {
  foreach ($p in $parts.GetEnumerator()) {
    if (& $vswhere -products '*' -requires $p.Value -property installationPath) { Ok $p.Key } else { Lack $p.Key $vsFix }
  }
  # ATL is found by its header: the component name differs between Visual Studio versions.
  $root = & $vswhere -products '*' -property installationPath | Select-Object -First 1
  if ($root -and (Get-ChildItem "$root\VC\Tools\MSVC\*\atlmfc\include\atlbase.h" -ErrorAction SilentlyContinue)) { Ok 'ATL for the C++ compiler' } else { Lack 'ATL for the C++ compiler' $vsFix }
  if ($sdk | Where-Object { & $vswhere -products '*' -requires $_ -property installationPath } | Select-Object -First 1) { Ok 'Windows SDK' } else { Lack 'Windows SDK' $vsFix }
}

# LLVM: the built-in voice needs libclang
$llvm = if ($env:LIBCLANG_PATH) { $env:LIBCLANG_PATH } else { 'C:\Program Files\LLVM\bin' }
if (Test-Path "$llvm\libclang.dll") { Ok "LLVM libclang ($llvm)" }
else { Lack 'LLVM (libclang.dll)' @('winget install LLVM.LLVM', 'If it is somewhere else: $env:LIBCLANG_PATH = "<folder holding libclang.dll>"') }

# The installer is made by the Tauri command line tool
if ($Installer) {
  if ((Get-Command cargo -ErrorAction SilentlyContinue) -and (cargo tauri --version 2>$null)) { Ok 'Tauri command line tool' }
  else { Lack 'Tauri command line tool (for the installer)' @('cargo install tauri-cli --version "^2" --locked') }
}

# Optional
if (Test-Path "$PSScriptRoot\tools\ffmpeg.exe") { Ok 'tools\ffmpeg.exe (bundled into the zip)' }
else { Write-Host "  note     tools\ffmpeg.exe is not there. That is fine: the app offers to download ffmpeg on first start." -ForegroundColor Yellow }
if (-not (Get-Command node -ErrorAction SilentlyContinue)) { Write-Host "  note     Node.js is only needed to run the interface tests (winget install OpenJS.NodeJS.LTS)." -ForegroundColor Yellow }

if ($missing) { Write-Host "`n$missing thing(s) missing. Run the lines above, open a new terminal, and run this again." -ForegroundColor Red; exit 1 }
Write-Host "`nReady to build." -ForegroundColor Green
