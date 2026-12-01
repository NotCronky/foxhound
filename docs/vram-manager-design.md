# Design: one manager for the card's memory (`VICTORY_VRAM_MANAGER`)

Status: proposal, 2026-12-01. Nothing here is built yet.

## Why

Under Proton on an RTX 4070 Ti SUPER 16 GB, every run either fills the card after about 6 minutes (5–10 fps, faces drawn without their textures) or ends in Xid 31 `FAULT_PDE`, a GPU read from memory that has no page table behind it. Both look like one problem: nothing owns the card's memory as a whole.

What happens today, in `crates/victory-gpu/src`:

| Owner | What it holds | When it gives memory back |
|---|---|---|
| `shadow.rs` | host copies of title buffers (windows, ~3.3 GB) | `let_go_idle`: unused for `ram_idle_ms` and `IDLE_FRAMES`; limits at 18% and 97% of the budget |
| `texture.rs` | copies of textures the title fills (6.5–7 GB), staging | `let_go_idle`: time since last use; staging when no list names it |
| `resource.rs` | copies the host renders to or writes (1.4 GB) | `let_go_idle`, by budget bands (90%) |
| `pool.rs` | 64 MiB blocks that textures and staging are cut from | a block goes back only when empty; a piece is reused after 2 s |
| `ahead.rs` | blocks made ahead | stops at 70% of the budget |
| `host.rs` | upload chunks, spare buffers | 75% and 90% of the budget |

- About 20 call sites create card memory (`CreateCommittedResource`, `CreatePlacedResource`, `CreateHeap`), and none of them goes through a shared count.
- `sweep()` (`host.rs:441`) is the only place memory goes back. It runs at most once a second and asks each owner in turn.
- Whether memory is idle is mostly a matter of time (`host::long_ago`), not of the GPU being done with it. A copy can be freed while a submitted list that the GPU hasn't reached yet still holds its address. Root views are raw GPU addresses in vkd3d-proton, so such a read faults the device. This is the likely cause of Xid 31; `VICTORY_BUFFER_TAIL_KB=64` only delayed it.
- When an allocation fails, nothing evicts to make room. Textures wait ("the card has no room for more"), and the frame draws without them.

## Goals

1. Never free card memory that a submitted, unfinished list may still read.
2. One budget and one eviction policy for every owner.
3. When room is short, free the least valuable memory right away, instead of waiting for the next sweep.
4. Report, once a second, what each class holds, so a run's log explains where the memory went.
5. Leave the old path in place behind a switch, for A/B runs.

Not a goal: changing how title memory maps to host copies (the windows, the arena in `memory.rs`), or the pool's block sizes.

## Design

### 1. The ledger (`vram.rs`)

One table, keyed by allocation id:

```rust
struct Entry {
    class: Class,          // Texture, TextureDead, Staging, Window, Arena, Target, Upload, Pipeline, Other
    bytes: u64,
    priority: u8,          // within the class; the owner can raise it (on screen this frame)
    last_frame: u64,       // last frame that recorded a use
    last_submit: u64,      // submission serial of the last list that named it
    pinned: u32,           // > 0 while a recording list holds it
    evict: Option<Box<dyn FnOnce() + Send>>, // the owner's own release (drops its tables' references)
}
```

- `vram::create(class, desc, ...)` wraps the D3D12 call and registers the entry. The ~20 call sites move to it, one owner per commit.
- Pool blocks are entries. Pieces cut from them are counted inside their block, so free space inside blocks is reported, not hidden.
- Totals per class are kept in atomics for the report and the budget check.

### 2. GPU-safe freeing

- Every submission to the host queue gets a serial, which is signalled on a host fence when the GPU finishes it. `ahead.rs`/`list.rs` already number submissions (`VICTORY_RELAY` sends up to 16 ahead).
- While a list records a use of an entry, the entry's `last_submit` is raised to that list's serial when the list is submitted.
- `vram::release(id)` does not free right away. It moves the entry to a **graveyard** with its `last_submit`. The graveyard frees an entry only once the host fence has passed that serial.
- The same rule applies to reusing a pool piece: no more fixed 2 s wait, the piece is reused once the fence has passed its serial.
- Unmapping title memory (`XMemMapPhysicalPages`, `VirtualFree` paths) that makes a window copy stale goes through `release`, never a direct free.

This one rule is what should end Xid 31 `FAULT_PDE`. A first test is step 2 on its own (below), with `VICTORY_BUFFER_TAIL_KB=0`.

### 3. One budget

- Read `QueryVideoMemoryInfo` (`host::video_memory`) at most every 100 ms and at every failed allocation.
- Three lines, as fractions of the budget the driver reports:
  - **target** (default 85%): the sweep frees down to here;
  - **high** (default 92%): `create` evicts before allocating;
  - **hard** (default 97%): only `Class::Texture` with priority "on screen" and `Target` may still allocate; the rest wait a frame.
- These replace the six limits listed above. Each owner keeps its own switch to opt out (for A/B), but under the manager they don't decide.
- Switches: `VICTORY_VRAM_TARGET`, `VICTORY_VRAM_HIGH`, `VICTORY_VRAM_HARD` (percent).

### 4. Eviction

When `create` would cross **high**, or an allocation returns `E_OUTOFMEMORY`:

1. Graveyard entries the fence has passed: free them.
2. Walk the classes in this order, least recently used first, skipping pinned entries and any used in the last 2 frames:
   `TextureDead` (title memory unmapped), `Staging`, `Upload` spare chunks, `Window` idle, `Texture` off screen, `Arena` idle, `Pipeline`.
3. Call the entry's `evict` (its owner drops its references), then `release` (graveyard).
4. Retry the allocation once. If it still fails, the owner keeps today's behaviour (the texture waits), and the log says which class was full.

The order is a table in `vram.rs`, so it can be tuned from run logs.

### 5. Report

Once a second, at info level, one line: budget, use, and per class bytes / entries / graveyard bytes / free bytes inside pool blocks. This replaces the card-memory part of `copystat.rs` when the manager is on.

## Switches

- `VICTORY_VRAM_MANAGER`: `0` (default for now) keeps today's path; `ledger` counts and reports only; `1` adds GPU-safe freeing; `full` adds the single budget and eviction.
- `scripts/play-proton.sh` sets the Proton default once a step is proven.

## Steps (one commit and one test run each)

1. **Ledger only** (`ledger`): register every allocation, print the report. No behaviour change. Test: the report adds up to vkd3d's use within ~5%.
2. **GPU-safe freeing** (`1`): submission serials, host fence, graveyard; pool reuse by fence. Test: a run with `VICTORY_BUFFER_TAIL_KB=0` goes past 10 minutes without Xid 31.
3. **Dead textures out first**: `TextureDead` entries freed at once through the graveyard, not kept until 93%. Test: the card fills later; note the time of the first "no room".
4. **Single budget and eviction** (`full`). Test: no "no room" in a 20-minute run; faces keep their textures; fps after 6 minutes stays near the early fps.
5. Make it the Proton default; remove the old limits once two runs agree.

## Risks

- **Too many entries:** about 24,000 textures load with the world. The ledger must take a lock briefly per create/release; keep per-class totals in atomics and the table sharded.
- **Raising `last_submit`:** missing one use site brings the fault back. Step 2 adds a diagnostics-build check: before freeing, the graveyard asserts that no list still being recorded names the entry.
- **Evicting something needed next frame:** the 2-frame guard and on-screen priority; the report shows re-uploads per second, so thrashing is visible.
- **A Windows-only codebase:** all of this sits on D3D12 calls we already make, nothing Proton-specific, so it should help native Windows too.
