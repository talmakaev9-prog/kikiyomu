#!/usr/bin/env bash
# Builds Kikiyomu on Linux: ./build.sh [--packages] [--no-voice] [--skip-check]
#   ./build.sh             program with the built-in voice: target/release/kikiyomu
#   ./build.sh --packages  also the .deb and AppImage in target/release/bundle/
set -e
cd "$(dirname "$0")"
packages=0; features="--features local-kokoro"; check=1
for a in "$@"; do case "$a" in --packages) packages=1;; --no-voice) features="";; --skip-check) check=0;; *) echo "Unknown option $a"; exit 2;; esac; done
[ "$check" = 1 ] && { if [ "$packages" = 1 ]; then ./check-prereqs.sh --packages; else ./check-prereqs.sh; fi || exit 1; }
[ -f "$HOME/.cargo/env" ] && . "$HOME/.cargo/env"
cargo build --release -p kikiyomu $features
echo "Built target/release/kikiyomu (keep the .so files from target/release next to it if there are any)."
if [ "$packages" = 1 ]; then
  (cd crates/app && cargo tauri build $features)
  ls target/release/bundle/deb/*.deb target/release/bundle/appimage/*.AppImage 2>/dev/null
fi
