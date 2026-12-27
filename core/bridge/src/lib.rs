//! Versioned C bridge. The pointer boundary is restricted to three small entry points.
#![deny(unsafe_op_in_unsafe_fn)]

mod mailbox;
pub mod transport;
use gargantua_contracts::MAX_FRAME;
use gargantua_runtime::Runtime;
use mailbox::{Channel, Issue};
use std::{
    collections::HashMap,
    panic::{AssertUnwindSafe, catch_unwind},
    path::Path,
    sync::{
        Arc, LazyLock, Mutex, MutexGuard,
        atomic::{AtomicU64, Ordering},
    },
    time::Duration,
};

const ABI: u32 = 1;
static SERIAL: AtomicU64 = AtomicU64::new(1);
static HANDLES: LazyLock<Mutex<HashMap<u64, Arc<Channel>>>> = LazyLock::new(Mutex::default);
static BUFFERS: LazyLock<Mutex<HashMap<u64, Box<[u8]>>>> = LazyLock::new(Mutex::default);

#[repr(C)]
pub struct CoreBuffer {
    pub token: u64,
    pub ticket: u64,
    pub bytes: *const u8,
    pub length: usize,
}
type Status<T = ()> = std::result::Result<T, Issue>;
fn serial() -> u64 {
    SERIAL.fetch_add(1, Ordering::Relaxed)
}
fn lock<T>(mutex: &Mutex<T>) -> Status<MutexGuard<'_, T>> {
    mutex.lock().map_err(|_| Issue::Failed)
}
fn channel(handle: u64) -> Status<Arc<Channel>> {
    lock(&HANDLES)?.get(&handle).cloned().ok_or(Issue::Closed)
}
fn boundary(f: impl FnOnce() -> Status) -> i32 {
    match catch_unwind(AssertUnwindSafe(f)) {
        Ok(Ok(())) => 0,
        Ok(Err(issue)) => issue as i32,
        Err(_) => Issue::Failed as i32,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn ga_core_abi_version() -> u32 {
    ABI
}
#[unsafe(no_mangle)]
pub extern "C" fn ga_core_buffer_size() -> usize {
    std::mem::size_of::<CoreBuffer>()
}

/// # Safety
/// Nonempty path must point to length readable bytes. Out must point to an aligned writable u64.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ga_core_open(
    abi: u32,
    path: *const u8,
    length: usize,
    out: *mut u64,
) -> i32 {
    boundary(|| {
        if abi != ABI {
            return Err(Issue::Incompatible);
        }
        if out.is_null() || !out.is_aligned() || length > 32768 || (length != 0 && path.is_null()) {
            return Err(Issue::Invalid);
        }
        let path = if length == 0 {
            None
        } else {
            // SAFETY: the caller owns the readable bytes until return. No pointer is retained.
            let bytes = unsafe { std::slice::from_raw_parts(path, length) };
            let path = Path::new(std::str::from_utf8(bytes).map_err(|_| Issue::Invalid)?);
            if !path.is_absolute() || bytes.contains(&0) {
                return Err(Issue::Invalid);
            }
            Some(path)
        };
        let runtime = Runtime::open(path).map_err(|e| match e.kind {
            "RootBusy" => Issue::Busy,
            "IncompatibleStore" => Issue::Incompatible,
            _ => Issue::Storage,
        })?;
        let id = serial();
        let queue = Channel::start(runtime)?;
        lock(&HANDLES)?.insert(id, queue);
        // SAFETY: checked the output pointer above; caller guarantees writable memory.
        unsafe { out.write(id) };
        Ok(())
    })
}
/// # Safety
/// Input must reference length readable bytes. Ticket must be aligned and writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ga_core_submit(
    handle: u64,
    input: *const u8,
    length: usize,
    ticket: *mut u64,
) -> i32 {
    boundary(|| {
        if input.is_null()
            || ticket.is_null()
            || !ticket.is_aligned()
            || length == 0
            || length > MAX_FRAME
        {
            return Err(Issue::Invalid);
        }
        let channel = channel(handle)?;
        let id = serial();
        // SAFETY: submit copies this borrowed slice before the call returns.
        channel.submit(id, unsafe { std::slice::from_raw_parts(input, length) })?;
        // SAFETY: the caller supplied a writable ticket.
        unsafe { ticket.write(id) };
        Ok(())
    })
}
#[unsafe(no_mangle)]
pub extern "C" fn ga_core_cancel(handle: u64, ticket: u64) -> i32 {
    boundary(|| channel(handle)?.cancel(ticket))
}
#[unsafe(no_mangle)]
pub extern "C" fn ga_core_abandon(handle: u64, ticket: u64) -> i32 {
    boundary(|| channel(handle)?.abandon(ticket))
}
/// # Safety
/// Out must be an aligned writable CoreBuffer. Release its token after the last read.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ga_core_drain(handle: u64, timeout_ms: u32, out: *mut CoreBuffer) -> i32 {
    boundary(|| {
        if out.is_null() || !out.is_aligned() {
            return Err(Issue::Invalid);
        }
        let (ticket, bytes) = channel(handle)?.receive(Duration::from_millis(timeout_ms.into()))?;
        let bytes = bytes.into_boxed_slice();
        let token = serial();
        let buffer = CoreBuffer {
            token,
            ticket,
            bytes: bytes.as_ptr(),
            length: bytes.len(),
        };
        lock(&BUFFERS)?.insert(token, bytes);
        // SAFETY: the boxed allocation remains stable until release, independently of the handle.
        unsafe { out.write(buffer) };
        Ok(())
    })
}
#[unsafe(no_mangle)]
pub extern "C" fn ga_core_release(token: u64) -> i32 {
    boundary(|| {
        lock(&BUFFERS)?
            .remove(&token)
            .map(drop)
            .ok_or(Issue::Invalid)
    })
}
#[unsafe(no_mangle)]
pub extern "C" fn ga_core_close(handle: u64) -> i32 {
    boundary(|| {
        let channel = lock(&HANDLES)?.remove(&handle).ok_or(Issue::Closed)?;
        channel.shutdown()
    })
}
