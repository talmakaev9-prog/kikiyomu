#!/usr/bin/env bash
# Checks that this Linux computer can build Kikiyomu and says what to install when it cannot.
#   ./check-prereqs.sh             what the program needs
#   ./check-prereqs.sh --packages  also what the .deb and AppImage need
# Exit code 0 means ready. Nothing is installed or changed. The install lines are for Debian and Ubuntu;
# on other distributions install the packages that provide the same libraries.
[ -f "$HOME/.cargo/env" ] && . "$HOME/.cargo/env"
missing=0
ok()   { printf '  ok       %s\n' "$1"; }
lack() { missing=$((missing+1)); printf '  MISSING  %s\n' "$1"; shift; for l in "$@"; do printf '           %s\n' "$l"; done; }
have() { command -v "$1" >/dev/null 2>&1; }
APT='sudo apt update && sudo apt install -y'

echo "Kikiyomu build prerequisites"
if have rustc && have cargo; then ok "Rust ($(rustc --version))"; else lack "Rust" "curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh" "Then open a new terminal."; fi
have cc && have pkg-config && ok "C compiler and pkg-config" || lack "C compiler and pkg-config" "$APT build-essential pkg-config curl wget file"
have cmake && ok "CMake" || lack "CMake" "$APT cmake"
for p in webkit2gtk-4.1:libwebkit2gtk-4.1-dev gtk+-3.0:libgtk-3-dev libssl:libssl-dev librsvg-2.0:librsvg2-dev ayatana-appindicator3-0.1:libayatana-appindicator3-dev xdo:libxdo-dev alsa:libasound2-dev; do
  mod=${p%%:*}; pkg=${p##*:}
  pkg-config --exists "$mod" 2>/dev/null && ok "$pkg" || lack "$pkg" "$APT $pkg"
done
if ldconfig -p 2>/dev/null | grep -q 'libclang' || ls /usr/lib/llvm-*/lib/libclang*.so* >/dev/null 2>&1; then ok "libclang"; else lack "libclang (the built-in voice needs it)" "$APT libclang-dev"; fi
if [ "$1" = "--packages" ]; then
  if have cargo && cargo tauri --version >/dev/null 2>&1; then ok "Tauri command line tool"; else lack "Tauri command line tool (for the .deb and AppImage)" 'cargo install tauri-cli --version "^2" --locked'; fi
fi
have ffmpeg && ok "ffmpeg (needed at run time to make audiobooks)" || echo "  note     ffmpeg is not installed: $APT ffmpeg   (the app can still start; it cannot make audiobooks without it)"
have node || echo "  note     Node.js is only needed to run the interface tests."
if [ "$missing" -gt 0 ]; then printf '\n%s thing(s) missing. Run the lines above, open a new terminal, and run this again.\n' "$missing"; exit 1; fi
printf '\nReady to build.\n'
