#!/usr/bin/env bash
# Builds vkd3d-proton (D3D12 on Vulkan) with a dxil-spirv new enough for the title's shaders, and puts
# d3d12.dll + d3d12core.dll beside victory.exe. Proton's own dxil-spirv overflowed its stack on 7 of
# the title's shaders, whose pipelines then never finished; play-proton.sh loads these DLLs instead
# (WINEDLLOVERRIDES="d3d12,d3d12core=n,b") when they are present.
#   scripts/build-vkd3d-linux.sh [release|diag]     which victory.exe to put them beside (default release)
# Env: VKD3D_SRC (default ~/src/vkd3d-proton). Needs git, meson, ninja, mingw-w64-gcc, glslang.
#
# Pins: the known-good build (CachyOS, RTX 4070 Ti SUPER, 2026-11-28). Change one at a time.
set -euo pipefail
repo="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
src="${VKD3D_SRC:-$HOME/src/vkd3d-proton}"
vkd3d_rev=2576c0b4adfae4a76d4c89d8cf5ec4f5ca795cff   # vkd3d-proton master, 2026-11-12
dxil_rev=4096eb8d                                    # dxil-spirv master, 2026-11-27 (newer than vkd3d's pin)
profile="${1:-release}"

for t in git meson ninja x86_64-w64-mingw32-gcc glslangValidator; do
  command -v "$t" >/dev/null || { echo "missing $t: sudo pacman -S git meson ninja mingw-w64-gcc glslang" >&2; exit 1; }
done

if [[ ! -d "$src/.git" ]]; then
  git clone --recurse-submodules https://github.com/HansKristian-Work/vkd3d-proton.git "$src"
fi
git -C "$src" fetch -q origin
git -C "$src" checkout -q "$vkd3d_rev"
git -C "$src" submodule update -q --init --recursive
git -C "$src/subprojects/dxil-spirv" fetch -q origin
git -C "$src/subprojects/dxil-spirv" checkout -q "$dxil_rev"
git -C "$src/subprojects/dxil-spirv" submodule update -q --init --recursive

build="$src/build-foxhound"
if [[ ! -f "$build/build.ninja" ]]; then
  meson setup "$build" "$src" --cross-file "$src/build-win64.txt" --buildtype release \
    -Denable_tests=false -Denable_extras=false
fi
ninja -C "$build"

out="$repo/target/x86_64-pc-windows-msvc/$profile"
mkdir -p "$out"
cp "$build/libs/d3d12/d3d12.dll" "$build/libs/d3d12core/d3d12core.dll" "$out/"
echo "d3d12.dll, d3d12core.dll -> $out"
