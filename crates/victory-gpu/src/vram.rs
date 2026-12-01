//! The card's memory, by what it holds: step 1 of `docs/vram-manager-design.md`.
//!
//! `VICTORY_VRAM_MANAGER=ledger` counts every allocation the main makers
//! hand out (host buffers, host textures, texture blocks and the pieces cut
//! from them) by class, in the card's memory or the PC's, and prints once a
//! second what each class holds beside the use the driver reports. What the
//! driver counts and no class does is "not counted" (makers not hooked yet,
//! vkd3d-proton's own memory). Nothing else changes: with the switch unset
//! (or `0`), [`made`] returns at once and nothing is attached to anything.
//!
//! An allocation is counted out when its object goes: [`made`] hangs a small
//! COM object of ours on it as private data, which D3D12 releases with it (as
//! `book.rs` does).

use std::ffi::c_void;
use std::sync::OnceLock;
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};

use windows::Win32::Graphics::Direct3D12::*;
use windows::core::{GUID, HRESULT, IUnknown, Interface};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub(crate) enum Class {
    /// Host copies of textures the title fills or the host draws to.
    Texture,
    /// Blocks of texture memory (`pool.rs`), whole.
    Block,
    /// Textures cut from blocks: counted in their block, kept apart to show
    /// how full blocks are.
    Piece,
    /// Buffers in the card's memory: copies of title buffers (windows),
    /// unordered-access buffers.
    CardBuffer,
    /// Upload and write-back buffers.
    Upload,
    /// Read-back buffers.
    Readback,
}

const CLASSES: usize = 6;
const NAMES: [&str; CLASSES] = ["textures", "texture blocks", "  of which in use", "card buffers", "upload", "read-back"];

/// Bytes and objects per class, `[card, pc]`.
static BYTES: [[AtomicU64; 2]; CLASSES] = [const { [const { AtomicU64::new(0) }; 2] }; CLASSES];
static COUNT: [[AtomicU64; 2]; CLASSES] = [const { [const { AtomicU64::new(0) }; 2] }; CLASSES];
static MADE: AtomicU64 = AtomicU64::new(0);
static GONE: AtomicU64 = AtomicU64::new(0);

/// `VICTORY_VRAM_MANAGER`: `ledger` (or `1`, `full`, which build on it once
/// written) counts; unset or `0` does nothing.
pub(crate) fn on() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| {
        let on = std::env::var("VICTORY_VRAM_MANAGER").is_ok_and(|v| !matches!(v.trim(), "" | "0"));
        if on {
            tracing::info!("card memory counted by class, reported once a second (VICTORY_VRAM_MANAGER)");
        }
        on
    })
}

#[repr(C)]
struct Notice {
    methods: &'static [*const (); 3],
    references: AtomicU32,
    class: u8,
    pc: u8,
    bytes: u64,
}

struct Methods([*const (); 3]);
// SAFETY: function addresses only.
unsafe impl Sync for Methods {}
static NOTICE: Methods = Methods([query as *const (), add_ref as *const (), release as *const ()]);

unsafe extern "system" fn query(this: *mut c_void, iid: *const GUID, out: *mut *mut c_void) -> HRESULT {
    // SAFETY: COM's arguments.
    unsafe {
        if out.is_null() {
            return HRESULT(0x8000_4003_u32 as i32);
        }
        if iid.as_ref().is_some_and(|iid| *iid == IUnknown::IID) {
            add_ref(this);
            *out = this;
            return HRESULT(0);
        }
        *out = std::ptr::null_mut();
    }
    HRESULT(0x8000_4002_u32 as i32)
}

unsafe extern "system" fn add_ref(this: *mut c_void) -> u32 {
    // SAFETY: one of ours, alive while a reference to it is.
    unsafe { (*this.cast::<Notice>()).references.fetch_add(1, Ordering::Relaxed) + 1 }
}

unsafe extern "system" fn release(this: *mut c_void) -> u32 {
    // SAFETY: as above; the last reference frees the box it was made as.
    unsafe {
        let left = (*this.cast::<Notice>()).references.fetch_sub(1, Ordering::AcqRel) - 1;
        if left == 0 {
            let gone = Box::from_raw(this.cast::<Notice>());
            let (c, p) = (gone.class as usize, gone.pc as usize);
            BYTES[c][p].fetch_sub(gone.bytes, Ordering::Relaxed);
            COUNT[c][p].fetch_sub(1, Ordering::Relaxed);
            GONE.fetch_add(1, Ordering::Relaxed);
        }
        left
    }
}

fn in_pc(props: &D3D12_HEAP_PROPERTIES) -> bool {
    match props.Type {
        D3D12_HEAP_TYPE_DEFAULT => false,
        D3D12_HEAP_TYPE_CUSTOM => props.MemoryPoolPreference != D3D12_MEMORY_POOL_L1,
        _ => true,
    }
}

fn count(object: &ID3D12Object, class: Class, pc: bool, bytes: u64) {
    const KEY: GUID = GUID::from_u128(0x7b3e19c4_52d0_4a8f_9e61_0c4d2f8a7b15);
    let (c, p) = (class as usize, pc as usize);
    BYTES[c][p].fetch_add(bytes, Ordering::Relaxed);
    COUNT[c][p].fetch_add(1, Ordering::Relaxed);
    MADE.fetch_add(1, Ordering::Relaxed);
    let notice = Box::into_raw(Box::new(Notice {
        methods: &NOTICE.0,
        references: AtomicU32::new(1),
        class: class as u8,
        pc: pc as u8,
        bytes,
    }));
    // SAFETY: a COM object of ours with one reference, which this drops; the
    // object takes its own and releases it when it goes.
    unsafe {
        let notice = IUnknown::from_raw(notice.cast());
        if object.SetPrivateDataInterface(&KEY, &notice).is_err() {
            // Never counted out: take it back out now.
            drop(notice);
        }
    }
}

/// Counts a resource made by one of ours as `class`, until it goes.
pub(crate) fn made(resource: &ID3D12Resource, class: Class) {
    if !on() {
        return;
    }
    let Ok(object) = resource.cast::<ID3D12Object>() else { return };
    // SAFETY: plain queries of a live resource.
    let desc = unsafe { resource.GetDesc() };
    let bytes = if desc.Dimension == D3D12_RESOURCE_DIMENSION_BUFFER {
        desc.Width
    } else {
        crate::host::made_host()
            // SAFETY: a plain query.
            .map_or(0, |h| unsafe { h.device.GetResourceAllocationInfo(0, &[desc]) }.SizeInBytes)
    };
    let bytes = if bytes == u64::MAX { 0 } else { bytes };
    let mut props = D3D12_HEAP_PROPERTIES::default();
    // SAFETY: as above; placed resources answer with their heap's.
    let pc = unsafe { resource.GetHeapProperties(Some(&mut props), None) }.is_ok() && in_pc(&props);
    count(&object, class, pc, bytes);
}

/// Counts a heap of ours (a block of texture memory), until it goes.
pub(crate) fn heap(heap: &ID3D12Heap, class: Class) {
    if !on() {
        return;
    }
    let Ok(object) = heap.cast::<ID3D12Object>() else { return };
    // SAFETY: a plain query of a live heap.
    let desc = unsafe { heap.GetDesc() };
    count(&object, class, in_pc(&desc.Properties), desc.SizeInBytes);
}

/// Once a second at most (from the sweep): what each class holds.
pub(crate) fn report(memory: Option<[u64; 4]>) {
    if !on() {
        return;
    }
    const MB: f64 = (1u64 << 20) as f64;
    let mut card = 0;
    let mut lines = String::new();
    for (i, name) in NAMES.iter().enumerate() {
        let [b0, b1] = [&BYTES[i][0], &BYTES[i][1]].map(|a| a.load(Ordering::Relaxed));
        let [c0, c1] = [&COUNT[i][0], &COUNT[i][1]].map(|a| a.load(Ordering::Relaxed));
        if i != Class::Piece as usize {
            card += b0;
        }
        lines.push_str(&format!(
            "\n  {name:<20} card {:>8.0} MB ({c0:>6})   pc {:>8.0} MB ({c1:>6})",
            b0 as f64 / MB,
            b1 as f64 / MB
        ));
    }
    let (budget, used) = memory.map_or((0, 0), |[b, u, ..]| (b, u));
    tracing::info!(
        "card memory by class: counted {:.0} MB, driver says {:.0} MB in use of {:.0} MB, not counted {:.0} MB; made {} gone {}{lines}",
        card as f64 / MB,
        used as f64 / MB,
        budget as f64 / MB,
        used.saturating_sub(card) as f64 / MB,
        MADE.load(Ordering::Relaxed),
        GONE.load(Ordering::Relaxed),
    );
}
