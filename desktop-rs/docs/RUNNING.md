# Running and building

## Build it

Open a terminal in the `desktop-rs` folder.

**Windows**

```powershell
.\check-prereqs.ps1 -Installer   # says exactly what is missing and the winget line that fixes it; changes nothing
.\installer.ps1                  # builds the installer: dist\Kikiyomu_0.1.0_x64-setup.exe
.\build.ps1                      # or the portable build: dist\Kikiyomu\kikiyomu.exe and dist\Kikiyomu-windows-x64.zip
```

Both scripts run the check first and stop with the fix lines if something is missing. They use the built-in voice. The first build takes 10 to 20 minutes and downloads about 300 MB; later builds take 2 to 4. To test without building an installer: `cargo run -p kikiyomu --features local-kokoro`.

What the check wants, with the lines it prints when one is missing:

```powershell
winget install Rustlang.Rustup                       # Rust (MSVC toolchain); open a new terminal afterwards
winget install Microsoft.VisualStudio.2022.BuildTools --override "--passive --wait --add Microsoft.VisualStudio.Workload.VCTools --includeRecommended --add Microsoft.VisualStudio.Component.VC.ATL --add Microsoft.VisualStudio.Component.VC.CMake.Project"
winget install LLVM.LLVM                             # libclang, for the built-in voice
cargo install tauri-cli --version "^2" --locked      # only for the installer
```

CMake comes with the Build Tools (the check looks for that component); you do not install it separately. Node.js is only for the interface tests (`node --test ui/*.test.mjs`). NuGet is not needed.

**Linux (Debian, Ubuntu)** (not run on a real Linux computer yet, see below)

```bash
./check-prereqs.sh --packages     # lists the missing packages as apt lines; changes nothing
./build.sh                        # program: target/release/kikiyomu
./build.sh --packages             # also the .deb and AppImage in target/release/bundle/
```

If the check lists missing packages, this installs all of them:

```bash
sudo apt update && sudo apt install -y build-essential pkg-config curl wget file cmake libwebkit2gtk-4.1-dev libgtk-3-dev libssl-dev librsvg2-dev libayatana-appindicator3-dev libxdo-dev libasound2-dev libclang-dev ffmpeg
curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh     # Rust; open a new terminal afterwards
```

Tests: `cargo test --workspace`, `cargo clippy --workspace --all-targets`, `node --test ui/*.test.mjs`.

## Run it

On Windows, run `Kikiyomu_0.1.0_x64-setup.exe` (see "Installer" below), or unzip `Kikiyomu-windows-x64.zip` and start `kikiyomu.exe`. The zip has `ffmpeg.exe` next to it.
Windows 10 and 11 already have the WebView2 runtime the window needs; the installer adds it when it is missing.

The first start shows a setup screen with the extras (ffmpeg about 120 MB, the voice model about 130 MB). Tick what you want, or press Not now; anything skipped can be installed later in Settings, Features. Downloads are checked against a SHA-256, resume after a stop, and fall back to a second link when the first fails (list: `crates/core/src/features.json`).

## More on the Windows scripts

`build.ps1` takes the ffmpeg to bundle from `tools\ffmpeg.exe` (or `-Ffmpeg path`). Without ffmpeg the app still runs, and offers to download it on first start. `-NoVoice` builds without the built-in voice (no LLVM needed). `-SkipCheck` skips the prerequisite check. Debug builds with the built-in voice crash on startup here; use release.

## Installer

```powershell
.\installer.ps1                 # Windows setup .exe in dist\
.\installer.ps1 -OfflineModel   # same, with the Kokoro model inside and ffmpeg inside (needs `tools\ffmpeg.exe`), so nothing is downloaded
```

It needs LLVM (see below) and `cargo install tauri-cli --version "^2" --locked`. The script builds with the built-in voice, then builds a per-user NSIS installer with the voice libraries and Microsoft's Visual C++ runtime inside. The runtime file is downloaded and its signature is checked to be Microsoft's. The installer runs it only when Windows lacks it (`crates/app/installer-hooks.nsh`) and embeds the WebView2 bootstrapper. Output: `dist\Kikiyomu_0.1.0_x64-setup.exe` (about 41 MB without the model).

`.github/workflows/desktop-rs.yml` runs the tests, then builds the Windows installer (with the model inside) and the Linux packages and uploads them. It has not run on GitHub yet.

## Linux

The commands are in "Build it". The `.deb` and AppImage are configured in `crates/app/tauri.linux.conf.json`; the `.deb` depends on `ffmpeg` and `libasound2`. **Nothing was built or run on Linux**: no Linux computer or WSL distribution was available. The graphics card (Vulkan) engine is Windows only for now. `ffmpeg` is found on `PATH` or next to the program. Reading PDFs needs a web view with a PDF viewer, which WebKitGTK does not have, so PDFs do not open in the reader on Linux. You can still turn them into audio.

## The built-in Kokoro voice

The scripts build with it. It needs **libclang** (LLVM), which the prerequisite check looks for. By hand:

```powershell
$env:LIBCLANG_PATH = 'C:\Program Files\LLVM\bin'
New-Item -ItemType Directory -Force target\release\deps, target\debug\deps   # the voice library's build step copies DLLs there
cargo build --release -p kikiyomu --features local-kokoro
```

The build prints linker warnings (LNK4098); they are harmless. The first build downloads the prebuilt sherpa-onnx libraries and the DLLs are copied next to `kikiyomu.exe` and into the zip.

The graphics card needs no special build. For any graphics card, Settings, Features, "Voice engine for any graphics card (Vulkan)" downloads a separate engine (about 290 MB, Windows). With an NVIDIA card (Windows), Settings, Features, "NVIDIA graphics card speed-up" downloads the CUDA build of the voice engine and NVIDIA's CUDA 11.8 and cuDNN 8 libraries (1.5 GB) and the full-quality model (350 MB) next to the program, then restart. The program folder must be writable (the per-user installer is).

In the app, open Settings, Voices & engine, download the model (about 130 MB) and press "Find the fastest setup". Then open the Voices tab and save a voice whose engine is "Built-in Kokoro" (speaker number, for example `3` for Heart) for the language you want.
To check the engine without the window: `cargo test -p kikiyomu-core --features sherpa --test local_kokoro -- --ignored --nocapture` (downloads the model, runs the benchmark, speaks a sentence).

## Settings and files

- The library folder (`Kikiyomu Library` next to the program by default; change it in Settings) holds books, audiobooks, the database and settings. Its path is remembered in `library-location.txt` next to the program.
- The server token is kept in the app's config folder, in a file named `server-token` (a second file, `server-token-auto`, marks one the app registered itself). API keys for other voice providers are in `provider-keys.json` there. Neither is part of a backup.
- Set `KIKIYOMU_FFMPEG` to use a specific ffmpeg.
