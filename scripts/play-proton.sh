#!/usr/bin/env bash
# Starts your own copy of the title on foxhound through Proton (umu-run) on Linux: the Linux counterpart of
# scripts/play-foxhound.ps1, with the same tested switches. Build first: scripts/build-linux.sh, and
# scripts/build-vkd3d-linux.sh for the vkd3d-proton that finishes all of the title's pipelines.
#
#   scripts/play-proton.sh <game folder or .exe>              Series X, 1440p, DLSS balanced if Streamline is set up
#   scripts/play-proton.sh <game> --series-s                  Series S profile (lightest)
#   scripts/play-proton.sh <game> --res 1080to1440|4k         other output (Series X only)
#   scripts/play-proton.sh <game> --dlss off|dlaa|quality|balanced|performance [--framegen]
#   scripts/play-proton.sh <game> --fps 60                    frame interval
#   scripts/play-proton.sh <game> --mangohud                  fps overlay + a frame-time CSV per run in the log folder
#   scripts/play-proton.sh <game> --build diag                diagnostics build
#   scripts/play-proton.sh <game> --prepare-only | --no-prepare
#   scripts/play-proton.sh <game> --set VICTORY_X=1 ...       add or override a switch (repeatable)
#   scripts/play-proton.sh -- <args...>                       raw victory.exe arguments under the same Proton setup
#
# Env: VICTORY_GAME_DIR (instead of <game>), PROTONPATH, WINEPREFIX, VICTORY_STREAMLINE_DIR (Linux path),
#      VICTORY_DEBUG=1 (Proton trace log), VICTORY_LINUX_LOGS.
# Every VICTORY_... switch is described in a comment where the code reads it.
set -euo pipefail
repo="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"

build=release console=series-x res=1440 dlss=balanced framegen=0 fps=0 prepare=1 prepare_only=0
game="${VICTORY_GAME_DIR:-}" raw=0 mangohud=0
declare -a more=() rawargs=()
while (($#)); do
  case "$1" in
    --) shift; raw=1; rawargs=("$@"); break ;;
    --series-s) console=series-s ;;
    --res) res="$2"; shift ;;
    --dlss) dlss="$2"; shift ;;
    --framegen) framegen=1 ;;
    --mangohud) mangohud=1 ;;
    --fps) fps="$2"; shift ;;
    --build) build="$2"; shift ;;
    --prepare-only) prepare_only=1 ;;
    --no-prepare) prepare=0 ;;
    --set) more+=("$2"); shift ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    -*) echo "unknown option $1" >&2; exit 2 ;;
    *) game="$1" ;;
  esac
  shift
done

victory="$repo/target/x86_64-pc-windows-msvc/$build/victory.exe"
[[ -f "$victory" ]] || { echo "No $victory: run scripts/build-linux.sh first." >&2; exit 2; }
command -v umu-run >/dev/null || { echo "umu-run missing: sudo pacman -S umu-launcher" >&2; exit 2; }

winpath() { local p; p="$(readlink -f "$1")"; printf 'Z:%s' "${p//\//\\}"; }

# --- Proton -------------------------------------------------------------------------------------------------
# Proton Experimental first: GE-Proton11-7 crashed in vkCreateComputePipelines on this title.
if [[ -z "${PROTONPATH:-}" ]]; then
  for c in "$HOME/.steam/steam/steamapps/common/Proton - Experimental" \
           "$HOME/.local/share/Steam/steamapps/common/Proton - Experimental"; do
    [[ -x "$c/proton" ]] && { PROTONPATH="$c"; break; }
  done
  [[ -n "${PROTONPATH:-}" ]] || PROTONPATH=GE-Proton   # umu fetches the latest
fi
export PROTONPATH GAMEID="${GAMEID:-umu-foxhound}"
# One fixed prefix and one fixed victory.exe path: the NVIDIA driver keeps compiled pipelines per program path.
export WINEPREFIX="${WINEPREFIX:-$HOME/Games/umu/foxhound}"
mkdir -p "$WINEPREFIX"
# NVAPI for DLSS / Frame Generation / Reflex under vkd3d-proton.
export PROTON_ENABLE_NVAPI=1 DXVK_ENABLE_NVAPI=1 PROTON_HIDE_NVIDIA_GPU=0
# vkd3d-proton built by scripts/build-vkd3d-linux.sh, beside victory.exe, in place of Proton's (whose
# dxil-spirv overflows its stack on 7 of the title's shaders, so those pipelines never finish).
if [[ -f "$(dirname "$victory")/d3d12core.dll" ]]; then
  export WINEDLLOVERRIDES="d3d12,d3d12core=n,b${WINEDLLOVERRIDES:+;$WINEDLLOVERRIDES}"
else
  echo "note: no d3d12core.dll beside victory.exe; Proton's vkd3d-proton may stall on some pipelines" >&2
fi
# Microsoft's d3dcompiler_47.dll beside victory.exe, in place of Wine's: the layer compiles its own helper
# shaders at run time (composer, argument clamp, ambient light, copies), and Wine's compiler rejects parts of
# them (e.g. InterlockedOr on RWByteAddressBuffer), so those passes were skipped or draws dropped.
# VICTORY_D3DCOMPILER=<path to an x64 d3dcompiler_47.dll> copies one there (any Windows install, Edge or
# a game ships one; nothing of Microsoft's is in this repository).
d3dc="$(dirname "$victory")/d3dcompiler_47.dll"
[[ -n "${VICTORY_D3DCOMPILER:-}" && ! -f "$d3dc" ]] && cp "$VICTORY_D3DCOMPILER" "$d3dc"
if [[ -f "$d3dc" ]]; then
  export WINEDLLOVERRIDES="d3dcompiler_47=n${WINEDLLOVERRIDES:+;$WINEDLLOVERRIDES}"
else
  echo "note: no d3dcompiler_47.dll beside victory.exe (VICTORY_D3DCOMPILER); some of the layer's own passes fail under Wine" >&2
fi
# A large NVIDIA shader cache that is never trimmed, so Vulkan pipelines survive between runs.
export __GL_SHADER_DISK_CACHE=1 __GL_SHADER_DISK_CACHE_SKIP_CLEANUP=1
export __GL_SHADER_DISK_CACHE_SIZE="${__GL_SHADER_DISK_CACHE_SIZE:-10737418240}"
export __GL_SHADER_DISK_CACHE_PATH="${__GL_SHADER_DISK_CACHE_PATH:-$HOME/.cache/foxhound/nv-shaders}"
# vkd3d-proton writes its pipeline cache to its working directory otherwise (the checkout, when run from it).
export VKD3D_SHADER_CACHE_PATH="${VKD3D_SHADER_CACHE_PATH:-$HOME/.cache/foxhound/vkd3d}"
mkdir -p "$VKD3D_SHADER_CACHE_PATH"
mkdir -p "$__GL_SHADER_DISK_CACHE_PATH"

logdir="${VICTORY_LINUX_LOGS:-$HOME/.local/state/foxhound/logs}"
mkdir -p "$logdir"
[[ -n "${VICTORY_DEBUG:-}" ]] && export PROTON_LOG=1 PROTON_LOG_DIR="$logdir"
# CachyOS CPU performance profile while running (gamemoderun spams inside the Proton sandbox).
wrap=()
if ((mangohud)); then
  # MangoHud's Vulkan layer sees vkd3d-proton's frames; every frame's time goes to a CSV (F2 stops/starts).
  export MANGOHUD=1 MANGOHUD_CONFIG="${MANGOHUD_CONFIG:-fps,frametime,frame_timing,gpu_stats,cpu_stats,vram,ram,autostart_log=1,log_interval=0,output_folder=$logdir}"
fi
command -v game-performance >/dev/null && wrap+=(game-performance)

# Proton's usual `run` verb starts programs through its steam.exe wrapper, which drops their console output.
# So the prefix is set up (and upgraded after a Proton update: NVAPI, DLSS's nvngx) with `run` once, and
# everything runs with `runinprefix`, which keeps stdout and stderr.
if [[ ! -f "$WINEPREFIX/version" || ( -d "$PROTONPATH" && "$PROTONPATH/version" -nt "$WINEPREFIX/version" ) ]]; then
  echo "Setting up the Proton prefix in $WINEPREFIX..."
  PROTON_VERB=run umu-run "$victory" --help >/dev/null 2>&1 || true
fi
export PROTON_VERB="${PROTON_VERB:-runinprefix}"
# `runinprefix` also skips the DLL overrides Proton sets with its prefix files (proton: update_prefix_files),
# so Wine's builtin dxgi and its own vkd3d (libvkd3d-1.dll) were used and crashed making the swapchain.
# Set them as Proton's `run` does: DXVK, vkd3d-proton (the prefix's, or the one beside victory.exe), NVAPI.
if [[ "$PROTON_VERB" == runinprefix ]]; then
  ovr="dxgi,d3d11,d3d10core,d3d9=n;d3d12,d3d12core=n,b;nvapi64,nvofapi64,nvapi=n;nvcuda=b"
  export WINEDLLOVERRIDES="$ovr${WINEDLLOVERRIDES:+;$WINEDLLOVERRIDES}"
fi

cd "$repo"   # victory.toml is read from here
if ((raw)); then exec "${wrap[@]}" umu-run "$victory" "${rawargs[@]}"; fi

# --- The title ----------------------------------------------------------------------------------------------
[[ -n "$game" && -e "$game" ]] || { echo "Give the folder of your own copy of the title (or set VICTORY_GAME_DIR)." >&2; exit 2; }
if [[ -d "$game" ]]; then
  mapfile -t found < <(find "$game" -maxdepth 1 -type f -iname '*.exe' ! -iname 'victory*.exe')
  ((${#found[@]} > 1)) && mapfile -t found < <(printf '%s\n' "${found[@]}" | grep -i '/game[^/]*$' || true)
  ((${#found[@]} == 1)) || { echo "$game has no one clear executable: give the title's .exe." >&2; exit 2; }
  game="${found[0]}"
fi
game_dir="$(dirname "$(readlink -f "$game")")"

# --- Switches: the tested set of scripts/play-foxhound.ps1 ---------------------------------------------------
declare -A s=(
  [VICTORY_THIN]=1 [VICTORY_JOIN_PARTS]=8 [VICTORY_RELAY]=2 [VICTORY_RELAY_COPY]=1 [VICTORY_WIDE_BACK]=1
  [VICTORY_CARD_REHASH_RUNS]=1 [VICTORY_JOIN_COPIES]=1 [VICTORY_CARD_STEPS]=2 [VICTORY_CARD_AWAKE]=1
  [VICTORY_CARD_BUFFERS_MIN_KB]=64 [VICTORY_INDIRECT_WINDOW]=1 [VICTORY_INDIRECT_BATCH]=2
  [VICTORY_UPLOAD_AHEAD]=1 [VICTORY_SHOW_AFTER]=1 [VICTORY_MAP_THREADS]=1
  [VICTORY_WC_NO_BACK]=1 [VICTORY_WC_NO_BACK_MIN_KB]=1024
  [VICTORY_SOFT_VIEWS]=copies
  [VICTORY_TEXTURE_POOL]=1 [VICTORY_RIPE_BLOCKS]=0 [VICTORY_TEXTURE_NO_WAIT]=1 [VICTORY_TEXTURE_CATCHUP]=0
  [VICTORY_TEXTURE_STAGE_MS]=16 [VICTORY_LEVELS_ON_DEMAND]=0
  [VICTORY_PRELUDE_UPLOADS]=1 [VICTORY_SHOW_NEW_LATER]=1 [VICTORY_POOL_SMALL]=0 [VICTORY_TABLED_REREAD]=1
  [VICTORY_QUEUE_HOST_TEXTURES]=0
  [VICTORY_TEXSPK_PASS_MS]=8 [VICTORY_PASSES_HOT]=1
  [VICTORY_SUBMIT_SPLIT]=1 [VICTORY_ASK_FIRST]=1 [VICTORY_OFF_LINE]=1
  [VICTORY_FAULT_UNLOCKED]=1
  [VICTORY_STORE_BESIDE]=1 [VICTORY_GUARD_HOT]=50
  [VICTORY_HEAP_SYNC_FIRST]=1 [VICTORY_SYNC_IN_PLACE]=1 [VICTORY_SPANS_QUICK]=1 [VICTORY_SYNC_FINE]=1
  [VICTORY_HEAP_SYNC_AT_SUBMIT]=1
  [VICTORY_HELPER_PRIORITY]=1
  [VICTORY_AMBIENT]=0.8 [VICTORY_AMBIENT_AIR]=1.5 [VICTORY_AMBIENT_SPECULAR]=1
  [VICTORY_EARLY_DEPTH]=1
  [VICTORY_LEAVE_OUT]=02384a60fda6f2d0,731a39171b568298
  [VICTORY_PIPELINE_BOOK]=1
  # Proton: draw without pipelines still compiling instead of waiting up to 500 ms a frame for them
  # (VIctory-NVIDIA on this machine: 3.7 -> ~22 fps with Proton's own vkd3d-proton).
  [VICTORY_PIPELINE_WAIT_MS]=0
  # Proton: write faults handled the careful way. With the guards' lock left out and the "opened" bit in
  # place of asking (the Windows defaults), several title threads writing to one block about 45 s in were
  # left unhandled under Wine, whose changes of protection are slower (crash at the FSR set-up, 3 of 3 runs;
  # 7 minutes without a crash this way).
  [VICTORY_FAULT_UNLOCKED]=0 [VICTORY_FAULT_ASK]=1
  # Proton: a hole in title memory asked about once in 15 frames, not at every refresh. Wine answers
  # VirtualQuery in 150-450 us (Windows: ~1 us); asking each of the pool's page-sized holes was 85-94% of
  # that time, 14,000-55,000 questions in 10 s, and the title's page mappings waited behind them.
  [VICTORY_HOLES_CALM]=15
  # Proton: 64 KiB of spare memory past every host buffer copy. A root constant buffer near a copy's end is read
  # past it; on Windows that reads neighbouring memory, under Proton on NVIDIA it was a GPU page fault (Xid 31)
  # that ended every run of 2026-12-01.
  [VICTORY_BUFFER_TAIL_KB]=64
)
if [[ $console == series-x ]]; then
  case "$res" in
    1440) s[VICTORY_NATIVE_1440P]=1 ;;
    1080to1440) s[VICTORY_RENDER_1080P]=1 ;;
    4k) ;;
    *) echo "--res: 1440, 1080to1440 or 4k" >&2; exit 2 ;;
  esac
fi
if [[ $dlss != off ]]; then
  sl="${VICTORY_STREAMLINE_DIR:-$HOME/sdk/streamline/bin/x64}"
  if [[ "$sl" != [A-Za-z]:* && -f "$sl/sl.interposer.dll" ]]; then
    s[VICTORY_DLSS]=1 s[VICTORY_DLSS_MODE]=$dlss s[VICTORY_STREAMLINE_DIR]="$(winpath "$sl")"
    ((framegen)) && s[VICTORY_FRAMEGEN]=1
  else
    echo "No NVIDIA Streamline in $sl (set VICTORY_STREAMLINE_DIR to its bin/x64, see README): running without DLSS."
  fi
fi
((fps > 0)) && s[VICTORY_FRAME_INTERVAL_US]=$(( (1000000 + fps / 2) / fps ))
for kv in "${more[@]}"; do s[${kv%%=*}]="${kv#*=}"; done

# Leftover switches in this shell are cleared; path settings stay (victory.toml gives them otherwise).
while IFS='=' read -r k _; do
  case "$k" in VICTORY_CONFIG|VICTORY_GAME_DIR|VICTORY_CACHE_DIR|VICTORY_DATA_DIR|VICTORY_LINUX_LOGS|VICTORY_DEBUG) ;;
    VICTORY_*) unset "$k" ;; esac
done < <(env)
for k in "${!s[@]}"; do export "$k=${s[$k]}"; done
switches="$(for k in "${!s[@]}"; do printf '%s=%s\n' "$k" "${s[$k]}"; done | sort | tr '\n' ' ')"

# --- Prepare: shaders once per build and switches, then the pipelines earlier runs asked for ----------------
if ((prepare)); then
  stamp_file="$HOME/.cache/foxhound/prepared-$build.txt"
  stamp="$(stat -c '%s %Y' "$victory") 32 $switches"
  if [[ "$(cat "$stamp_file" 2>/dev/null)" != "$stamp" ]]; then
    echo "Translating the title's shaders (once per build: a few minutes, up to 15 on a first install)..."
    if VICTORY_HOST_WAVE=32 umu-run "$victory" shaders "$(winpath "$game_dir")" 2>&1 | tail -n 3; then
      mkdir -p "$(dirname "$stamp_file")"; printf '%s' "$stamp" > "$stamp_file"
    fi
  fi
  echo "Compiling the pipelines earlier runs asked for (seconds, or minutes after a new build or driver)..."
  VICTORY_HOST_WAVE=32 umu-run "$victory" warm 2>&1 | tail -n 2 || true
fi
((prepare_only)) && exit 0

stamp="$(date +%Y%m%d-%H%M%S)"
log="$logdir/foxhound-$stamp.log"
[[ -n "${VICTORY_LOG:-}${RUST_LOG:-}" ]] || export VICTORY_LOG=warn,victory_gpu::vram=info  # the card-memory ledger (VICTORY_VRAM_MANAGER) reports at info
{ echo "# console=$console build=$build proton=$PROTONPATH switches: $switches"; } > "$log"
echo "Log: $log"
"${wrap[@]}" umu-run "$victory" run "$(winpath "$game")" --console "$console" --execute 2>&1 | tee -a "$log"
exit "${PIPESTATUS[0]}"
