//! The boundary between rnote's engine and the Swift front end. See `docs/ffi.md`.
//!
//! Two interfaces onto the same documents: UniFFI for commands and state ([EngineCore], [DocumentHandle]),
//! and a C ABI for the hot path (pen samples in, frames out), declared in `include/mnote.h`.

// A panic must be catchable, it may never take the app down.
#[cfg(panic = "abort")]
compile_error!("mnote-ffi needs panic = \"unwind\"");

// Modules
pub mod capi;
mod core;
pub mod frame;
mod guard;
mod memory;
mod session;
pub mod types;

// Re-exports
pub use crate::core::{DocumentDelegate, DocumentHandle, EngineCore, source_format_version};
pub use types::*;

// Renames
extern crate parry2d_f64 as p2d;

uniffi::setup_scaffolding!();
