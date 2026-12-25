//! How large a document may be before the user is asked.

/// Memory which opening a document may take without asking: a quarter of the machine's, and on iOS
/// not more than half of what is still left to the app.
pub(crate) fn large_document_bytes() -> u64 {
    // SAFETY: plain queries.
    let physical = unsafe {
        let pages = libc::sysconf(libc::_SC_PHYS_PAGES);
        let size = libc::sysconf(libc::_SC_PAGESIZE);
        pages.max(0) as u64 * size.max(0) as u64
    };
    let budget = if physical > 0 { physical / 4 } else { 1 << 30 };
    match available() {
        0 => budget,
        left => budget.min(left / 2),
    }
}

#[cfg(target_os = "ios")]
fn available() -> u64 {
    unsafe extern "C" {
        fn os_proc_available_memory() -> usize;
    }
    // SAFETY: a plain query, 0 where it is not supported.
    unsafe { os_proc_available_memory() as u64 }
}

#[cfg(not(target_os = "ios"))]
fn available() -> u64 {
    0
}
