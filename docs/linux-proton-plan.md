# Plan: build on CachyOS, run through Proton

Status: plan, nothing implemented yet. foxhound targets `x86_64-pc-windows-msvc` only
(`rust-toolchain.toml`) and talks to Win32/D3D12 directly, so the route is: cross-build a
Windows `victory.exe` on Linux, run it under Proton (vkd3d-proton turns D3D12 into Vulkan).

The code already knows about Wine/Proton: `on_wine()` changes title-memory sections
(`crates/victory-hle/src/modules/xmem.rs`), vkd3d-proton pipeline workarounds
(`crates/victory-gpu/src/pipeline/host.rs`, `pipeline/library.rs`), the WARP adapter quirk
(`crates/victory-gpu/src/host.rs`), and pipelines kept between starts (PR #66).

## Proven in the earlier VIctory-NVIDIA tree

A sibling tree (the VIctory fork foxhound derives from) already ran on this machine
(CachyOS, RTX 4070 Ti SUPER, driver 620.x). What it showed:

- **Cross-build works** with `cargo xwin build --release --locked -p victory --target
  x86_64-pc-windows-msvc` (clang + lld + cargo-xwin, pinned toolchain).
- **Proton Experimental, not GE-Proton 11-7**: GE crashed in `vkCreateComputePipelines`.
- **Proton's dxil-spirv overflows its stack on 7 of the title's shaders**, so those pipelines
  never finish. Fix: a vkd3d-proton built from source with a newer dxil-spirv
  (`~/src/vkd3d-proton`, `build64`), with `d3d12.dll` + `d3d12core.dll` placed beside
  `victory.exe` and `WINEDLLOVERRIDES="d3d12,d3d12core=n,b"`. This was the big fps win.
- **`VICTORY_PIPELINE_WAIT_MS=0`**: don't stall a frame on pipelines still compiling (the
  default 500 ms/frame on the stuck pipelines took it from ~22 to 3.7 fps). foxhound reads it.
- **`VICTORY_GUARD_HOT=50`**: write-guard faults cost ~150 us each under Wine (~360/frame);
  keeping hot blocks open gave ~22.3 -> ~23.3 fps. foxhound reads it.
- **NVAPI for DLSS**: `PROTON_ENABLE_NVAPI=1 DXVK_ENABLE_NVAPI=1 PROTON_HIDE_NVIDIA_GPU=0`.
- **Skip the Agility SDK path**: D3D12 is vkd3d-proton, not Windows 10's. VIctory-NVIDIA had
  `VICTORY_WINDOWS_BUILD` (`apps/victory/src/main.rs`) to fake the Windows build; foxhound
  does not have it yet (port it, or detect Wine in `agility.rs`).
- **Big persistent NVIDIA shader cache**: `__GL_SHADER_DISK_CACHE=1`,
  `__GL_SHADER_DISK_CACHE_SKIP_CLEANUP=1`, 10 GB size, fixed path.
- **Preload outside the game**: the F1 menu's preload restarts itself, and the restart does not
  come back under Proton; run the preload as its own step first.
- **`game-performance`** (CachyOS) as the CPU-governor wrapper; `gamemoderun` spams inside the
  Proton sandbox.
- **Logs per run** to `~/.local/state/victory/logs` (`VICTORY_LOG_FILE` + `tee` of the
  console); `PROTON_LOG=1` only on demand, it logs every handled exception.
- Seen in every console log, harmless so far: `unable to use parent for game drive, path
  /home` (game under `$HOME`). Moving the game outside `/home` or to its own mount silences it.

The later boot crashes in that tree came after its own changes, not from the Proton setup;
start from the known-good setup above and change one thing at a time.

## Steps

1. **Cross-build** — add `scripts/build-linux.sh` (port of the VIctory-NVIDIA one):
   checks clang/lld-link/cargo-xwin, then `cargo xwin build`. Verify `delayimp.lib` is in
   `~/.xwin/crt/lib/x86_64` (`apps/victory/build.rs` links it for MSVC); if lld-link rejects
   `/EXPORT:...,DATA`, gate those args. Smoke tests:
   `CARGO_TARGET_X86_64_PC_WINDOWS_MSVC_RUNNER=wine cargo xwin test --workspace` (skip the
   dxil.dll validator tests at first).
2. **Fixed vkd3d-proton** — done: `scripts/build-vkd3d-linux.sh [release|diag]`. It pins
   vkd3d-proton `2576c0b4` (2026-11-12) with its dxil-spirv submodule moved to `4096eb8d`
   (2026-11-27, newer than vkd3d's own pin), builds with meson + mingw-w64
   (`build-win64.txt` cross file, release, no tests/extras) into `build-foxhound`, and copies
   `d3d12.dll` and `d3d12core.dll` beside `victory.exe`. The fresh build matches the
   known-good DLLs' sizes. Upstream vkd3d-proton master now pins dxil-spirv `993e868a`, past
   the fix; moving to it is a later, separate test.
3. **Launch script** — done: `scripts/play-proton.sh <game folder>`, the Linux counterpart of
   `play-foxhound.ps1` with the same options (`--series-s`, `--res`, `--dlss`, `--framegen`,
   `--fps`, `--build`, `--prepare-only`, `--no-prepare`, `--set K=V`) and the same switch set,
   plus `VICTORY_PIPELINE_WAIT_MS=0`. Switches go as environment (Wine forwards them). Proton
   Experimental by default, prefix `~/Games/umu/foxhound`, NVAPI on, the built vkd3d-proton
   loaded when present, 10 GB NVIDIA shader cache, `game-performance` wrapper, logs in
   `~/.local/state/foxhound/logs`. `scripts/play-proton.sh -- <args>` runs any victory.exe
   command (e.g. `-- config`).
   Found: Proton's `run` verb goes through steam.exe and drops console output; the script
   sets the prefix up once with `run` (that installs nvapi64/nvngx) and runs everything with
   `PROTON_VERB=runinprefix`, which keeps it.
4. **Agility SDK under Wine** — port `VICTORY_WINDOWS_BUILD` or skip the Agility prompt when
   `on_wine()`; keep `d3d12.dll` delay-loaded so the override from step 2 wins.
5. **First runs, no DLSS** — `victory.exe config`, then the title with Series S profile,
   then Series X 1440p. One change at a time; keep each run's logs.
6. **Memory** — the title commits ~48 GB. Make RAM + swap/zram cover ~52 GB, keep
   `vm.overcommit_memory` at 0 or 1. Prefix on ext4/btrfs/xfs (sparse section files).
7. **DLSS / Frame Generation** — Streamline SDK per `docs/dlss.md`, then
   `upscaler-check --device` and `--present` under Proton.
8. **Launcher (optional)** — `Foxhound.exe` needs .NET Framework's `csc.exe`; try Mono `mcs`
   or protontricks `dotnet48`. Its settings could feed `play-proton.sh` instead.

## Risks

- vkd3d-proton coverage of the title's D3D12 use (tiled resources, new pipelines). Tools:
  `VICTORY_D3D12_DEBUG`, the diag build, `PROTON_LOG=1`, `VKD3D_DEBUG`.
- Win32-only features (keep-awake, page-file warning, registry GPU pick) may warn or need
  their `VICTORY_*` switch off.
- Expect lower fps than the README's Windows figures on NVIDIA + vkd3d-proton.

## Stutter under Proton: findings of 2026-12-01

**Cause of the burst freezes: `VirtualQuery` under Wine.**
- On Windows a `VirtualQuery` call takes about 1 µs. Under Wine it takes 150–450 µs, because Wine walks the region's pages behind the process's one virtual-memory lock.
- The diag timelines had 14,000–55,000 such calls in 10 s.
- 85–94% of that time came from `uncommitted_end` in `watch.rs` `guard_locked`. It asks once per page-sized hole in the title's pool, at every refresh.
- The title's `XMemMapPhysicalPages` waited behind that lock. It was the top item in the slow frames' wait chains (3.1–3.9 s of every 10 s recording during bursts).
- Found with `ask: ...` timeline spans around each `VirtualQuery` site (timeline2 run).

**Fix: `VICTORY_HOLES_CALM=15`** (Proton default; 0 elsewhere). A hole is asked about once in 15 frames, not at every refresh.

**Tried and dropped:** `VICTORY_SOFT_VIEWS=1`, which keeps the title's own mappings out of Windows as well. Under Proton the title crashed about 6 s in (null read at image+0x3d5ebe).

**Measured** (release build, 800 s, Series S, DLSS off):

| | Baseline (10 min) | With the fix |
|---|---|---|
| First 6 minutes | — | 15–30 fps, median ~40 ms |
| Frames > 100 ms, first 270 s | ~1.0 a second | 0.52 a second (about halved) |
| Whole run: median frame time | 33.4 ms | 42.7 ms |
| Whole run: frames > 100 ms | 605 | 1,871 |
| Whole run: average fps | — | 15.2 |

The whole-run numbers are dominated by what came after 6 minutes, described below.

**Open: the card runs out of memory after about 6 minutes.**
- Video memory climbed steadily to 15.6 GB of 16.
- At 374 s the log says "textures picked by index: the card has no room for more; they wait". From then on the run held at 5–10 fps until the game froze.
- `VICTORY_VRAM_BUDGET_MB=10240` did not help earlier.
- Next: find what fills the card (textures picked by index that are never let go, or repeated "changed after its upload" re-uploads) and evict it.

### Diag run with memory reports (2026-12-01, 07:35)

**Card memory, as foxhound reads it through vkd3d-proton.**
- The budget fell from 14.7 GB to 13.6 GB over the run; use rose to 12.7 GB. foxhound stays inside the budget it is given.
- At 3 minutes, what the card held:

| What | Size |
|---|---|
| Host copies of textures the title fills | 6.5–7.1 GB |
| Host copies the host renders to or writes | 1.4 GB |
| Windows (copies of title buffers) | 3.3 GB |

- Of the texture copies, about 2.4 GB were textures whose title memory was no longer mapped. No slot showed them; the sweep kept them because it waits for them to go idle.
- The sweep began letting textures go only at about 93% of the budget (0.4 GB, then 1.7 GB, between 07:37:49 and 07:38:51).

**Every run today ends in a GPU page fault, not a crash of ours.**
- The kernel log has `NVRM: Xid 31 ... MMU Fault: ENGINE GRAPHICS GPCCLIENT_GCC ... FAULT_PDE ACCESS_TYPE_VIRT_READ` at the moment each run froze: 06:16, 06:27, 06:44, 06:53, 07:26 (the release run) and 07:38:52 (this run).
- The fault address is nearly always the same GPU address, `0x5_8d249000`.
- GCC is the GPU's constant cache. A shader read constants, or a root descriptor, at a GPU virtual address whose memory had been freed or was never mapped.
- vkd3d-proton passes root CBV/SRV/UAV as raw GPU addresses, which have no robustness, so a dangling one faults the device. The Windows driver may tolerate it where Linux does not.
- Suspects: a root or constant-buffer view of a host buffer that was let go (windows outside buffers: 681 let go, 3.2 GB), or one made from an address off its copy ("constant buffer not 256-byte aligned on the host" is in the logs).

### Tail padding and the 07:52 release run (2026-12-01)

**`VICTORY_BUFFER_TAIL_KB=64` (`fdfba3b`) delays the fault but does not fix it.**
- `VICTORY_CBV_PAD` (scratch copies of root CBVs) lost the device at boot (Xid 32) and was reverted.
- `VICTORY_BUFFER_TAIL_KB` leaves spare memory past each host buffer copy. With 64 KiB, the 07:52 run went past the usual freeze point.
- At 07:57:31 the device was removed (`0x887A0005`). The kernel shows Xid 31 `FAULT_PDE` at `0x4005_8d7ff000` and `0x7_01491000`, the same `0x5_8d7ff000` page as earlier runs.
- `FAULT_PDE` usually means a whole 2 MiB region has no page table behind it. A read a few KB past a copy would not look like that, so padding cannot be the full fix. Likely cause: a region is freed or unmapped while a list still reads it.
- The card first had no room at 07:56:10 ("the card has no room for more; they wait"), 81 s before the fault. Memory pressure may be involved; not proven.

**Faces looked like clay and sweaty in that run.**
- The "changed after its upload with nothing to tell of it" warnings are not new: 200 (the cap) in the 07:35 run, before the tail fix.
- Lead hypothesis: once the card is full, textures wait, and faces are drawn without their detail, normal and roughness maps. Not yet confirmed.
- Next test: an A/B run with `--set VICTORY_BUFFER_TAIL_KB=0`, noting whether faces look wrong before the card fills (about 6 min).

### Card-memory ledger runs (2026-12-01, 08:22 and 08:29)

`VICTORY_VRAM_MANAGER=ledger` (commit `a3db74c`) counts the card's memory by class. It accounts for about 88% of what the driver reports; the rest (~1.5 GB) is vkd3d-proton's own memory and makers not hooked.

**08:22 run, 64 MiB texture blocks:**
- The card was full (13.1 of 13.7 GB) 2 minutes after the world began loading.
- Texture blocks: 7.2 GB, of which 5.1–6.4 GB in use. A block goes back only when empty, so 1.1–2.1 GB stayed free inside blocks. When the sweep let 1.3 GB of textures go, the blocks stayed at 7,232 MB.
- Card buffers (windows) 3.0 GB, host textures 1.4 GB. Upload buffers: ~7 GB, in the PC's memory.
- First "no room" at 08:27:36; Xid 31 (`0x5_8d249000`, `0x7_0d249000`, `0x6_01492000`) at 08:28:06, with use at 99% of the budget.

**08:29 run, `VICTORY_TEXTURE_BLOCK_MB=16`:**
- After 70 s of play, blocks held 4,288 MB with 4,282 MB in use: almost no space lost inside blocks so far. The run was too short to see the sweep.
- **Xid 31 at `0x5_8d249000` at 08:30:25, with the card at 69% of its budget (9.96 of 14.35 GB).** So the GPU fault does not need a full card. The earlier link between "no room" and the fault was timing, not cause.
- The fault address `0x5_8d249000` repeats across processes and runs: a fixed allocation is read after it is gone, or one that never existed. 20 s before, the log had "constant buffer not 256-byte aligned on the host address=0x4da2ef90".

**Next:** a diagnostics build with `VICTORY_D3D12_DRED=1`, so `book::at_loss` names what owned `0x5_8d249000` and when it went.

**08:32 diagnostics run (`--build diag`, `VICTORY_D3D12_DRED=1`, 16 MiB blocks):** played ~7 minutes without a crash, at a very low frame rate (the diagnostics build). One "no room" at 08:34:42. Xid 31 at `0x7_0d249000` and `0x7_017ff000` came at 08:39:23, one second after the last log line, as the game was quit: the same addresses fault while it tears down and frees memory, with no device-loss report (the process was going). A slower frame rate kept the fault away during play. Both point to memory freed while the GPU still reads it, which is step 2 of `docs/vram-manager-design.md`.

**08:43 diagnostics run with `VICTORY_WATCH_VA`** (commit `0b6143f`): no buffer, texture, block or root descriptor of ours was ever made, let go or set at any of the six fault addresses. Xid 31 at `0x5_8d249000` came again at quit (08:46:26). So the faulting memory is not one of the resources the book records. Next suspects are memory vkd3d-proton owns, or our descriptor heaps, which the book does not record (on NVIDIA, vkd3d-proton reads descriptor heaps through the same constant cache). Next run: release build with `VKD3D_CONFIG=fault`, so vkd3d-proton's address-binding report names the owner when the device is lost.
- Separate bug seen in the same run: `POOL: the card reads a pooled texture's first level past the end of the piece` (4×2048 BC1, 1 level: first level 0x1ff08 bytes in a 0x10000 piece). The pool sizes that texture's piece at half what it needs, so the card reads the next texture's memory. Not the Xid (that memory is mapped), but it may show as wrong textures.

**08:48 release run with `VKD3D_CONFIG=fault`:** ended after ~75 s of play in a CPU crash, not the GPU fault. The title wrote to address 0 at `victory-image+0x23cf683` (called from `+0x2215c35`), a site not seen in earlier runs. During teardown the kernel logged Xid 109 (context switch timeout) and an Xid 31 at `0x1813d0`. The device was not lost while the game ran, so vkd3d-proton's fault report did not fire. Rerun to get the report.
- Correction: the `POOL: ... past the end of the piece` error was a false alarm. The check measured the first level as a copy lays it out (rows padded to 256 bytes: 512 rows × 256 = 0x1ff08 for 4×2048 BC1). The driver gives that texture one 64 KiB piece, and on the card it is about 4 KiB. The check now caps the size at what the driver says the texture takes (diagnostics only; the pool is unchanged).

**08:53 release run with `VKD3D_CONFIG=fault`:** the same title null write at `victory-image+0x23cf683` after about 4 minutes, then Xid 31 at `0x7_01491000` and `0x7_017ff000` 13–46 s later as the process went down. That is 2 of 2 runs with `VKD3D_CONFIG=fault`, and none of today's other runs: that config makes the title crash on the CPU (probably something vkd3d-proton does differently with fault reporting on, which the title does not expect) before any device loss, so its fault report never prints. Not usable here. Next: log the GPU address ranges of our own descriptor heaps, the remaining suspect the book does not record.
