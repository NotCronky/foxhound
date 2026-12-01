#!/usr/bin/env bash
# Cross-builds victory.exe (the Windows MSVC target) on Linux with cargo-xwin, to run through Proton.
#   scripts/build-linux.sh                 release build
#   scripts/build-linux.sh --profile diag --features diagnostics
# Needs clang and lld (Arch/CachyOS: sudo pacman -S clang lld) and cargo-xwin (installed if missing).
# The toolchain comes from rust-toolchain.toml. Output: target/x86_64-pc-windows-msvc/<profile>/victory.exe
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")/.."

for t in clang clang-cl lld-link; do
  command -v "$t" >/dev/null || { echo "missing $t: sudo pacman -S clang lld" >&2; exit 1; }
done
command -v cargo-xwin >/dev/null || cargo install --locked cargo-xwin
rustup show active-toolchain >/dev/null   # installs the pinned toolchain if needed
rustup target add x86_64-pc-windows-msvc >/dev/null

profile=release
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  [[ "${args[i]}" == --profile ]] && profile="${args[i + 1]:-release}"
done
[[ " $* " == *" --profile "* ]] || args=(--release "${args[@]}")

cargo xwin build --locked -p victory --target x86_64-pc-windows-msvc "${args[@]}"
echo "built: target/x86_64-pc-windows-msvc/$profile/victory.exe"
