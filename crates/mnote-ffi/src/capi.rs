//! The C ABI of the hot path, declared in `include/mnote.h`.
//!
//! Every function may be called from any thread and never blocks on the engine.

// Imports
use crate::frame::{MnoteCamera, MnoteFrame, MnoteFrameView};
use crate::session;
use std::panic::catch_unwind;

/// `MnotePenSample.phase`.
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MnotePenPhase {
    Down = 0,
    Move = 1,
    Up = 2,
    Hover = 3,
    Cancel = 4,
}

/// `MnotePenSample.tool`.
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MnoteTool {
    Pen = 0,
    Eraser = 1,
    Mouse = 2,
    Touch = 3,
}

/// Bits of `MnotePenSample.modifiers`. `Ctrl` is the engine's primary modifier: send Command as it.
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MnoteModifier {
    Shift = 1,
    Ctrl = 2,
    Alt = 4,
}

/// Larger pushes are queued in pieces of this size.
const CHUNK: usize = 4096;

/// One input sample.
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct MnotePenSample {
    /// Seconds since boot without sleep: `NSEvent.timestamp`, `UITouch.timestamp`, `CACurrentMediaTime()`.
    pub time_s: f64,
    /// Surface points, origin top-left, y down.
    pub x: f64,
    pub y: f64,
    /// 0..=1. Ignored for mouse and touch.
    pub pressure: f64,
    pub tilt_x: f64,
    pub tilt_y: f64,
    /// `MnotePenPhase`.
    pub phase: u8,
    /// `MnoteTool`.
    pub tool: u8,
    /// `MnoteModifier` bits.
    pub modifiers: u8,
}

/// Queue samples, oldest first. Returns the command sequence number, or 0 if nothing was queued
/// (unknown, closed or crashed document, or no samples). A move or hover with a position which
/// is not finite is dropped; a down, up or cancel is kept at a neighbouring position.
///
/// # Safety
/// `samples` must point to `n` samples.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mnote_pen_push(doc: u64, samples: *const MnotePenSample, n: usize) -> u64 {
    if samples.is_null() || n == 0 {
        return 0;
    }
    catch_unwind(|| {
        // SAFETY: the caller guarantees `n` samples.
        let samples = unsafe { std::slice::from_raw_parts(samples, n) };
        session::lookup(doc).map_or(0, |d| {
            samples
                .chunks(CHUNK)
                .fold(0, |_, chunk| d.push_pen(chunk.to_vec()))
        })
    })
    .unwrap_or(0)
}

/// Throw away the pen input since the last pen down, such as a palm's stroke once the Pencil
/// arrives. It takes its place in the queue: samples pushed before belong to what is discarded,
/// samples pushed after do not. No undo step is added. Returns the command sequence number, or 0.
#[unsafe(no_mangle)]
pub extern "C" fn mnote_pen_discard(doc: u64) -> u64 {
    catch_unwind(|| session::lookup(doc).map_or(0, |d| d.post(session::Session::discard_input)))
        .unwrap_or(0)
}

/// Set the view. Only the latest value matters. Returns the camera sequence number, or 0.
///
/// # Safety
/// `camera` must be null or point to a camera.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mnote_camera_set(doc: u64, camera: *const MnoteCamera) -> u64 {
    catch_unwind(|| {
        // SAFETY: the caller passes null or a camera.
        let Some(camera) = (unsafe { camera.as_ref() }) else {
            return 0;
        };
        let c = camera;
        let values = [
            c.offset_x,
            c.offset_y,
            c.zoom,
            c.scale_factor,
            c.width,
            c.height,
        ];
        if !values.iter().all(|v| v.is_finite()) {
            return 0;
        }
        session::lookup(doc).map_or(0, |d| d.set_camera(*camera))
    })
    .unwrap_or(0)
}

/// Advance animations by one display frame. Returns the command sequence number, or 0.
/// `target_time` is not used: the engine's animations step per call, not by time.
#[unsafe(no_mangle)]
pub extern "C" fn mnote_tick(doc: u64, target_time: f64) -> u64 {
    // The engine's animations are not timed, one tick is one frame.
    let _ = target_time;
    catch_unwind(|| session::lookup(doc).map_or(0, |d| d.tick())).unwrap_or(0)
}

/// The newest frame, or null if there is none newer than `last_seq` or the document is unknown.
/// Each non-null result must be released exactly once.
#[unsafe(no_mangle)]
pub extern "C" fn mnote_frame_acquire(doc: u64, last_seq: u64) -> *mut MnoteFrame {
    catch_unwind(|| {
        session::lookup(doc)
            .and_then(|d| d.acquire_frame(last_seq))
            .map_or(std::ptr::null_mut(), |f| {
                Box::into_raw(Box::new(MnoteFrame(f)))
            })
    })
    .unwrap_or(std::ptr::null_mut())
}

/// The frame's contents, valid until release, also after the document is closed.
///
/// # Safety
/// `frame` must be null or an unreleased frame.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mnote_frame_view(frame: *const MnoteFrame) -> *const MnoteFrameView {
    // SAFETY: the caller passes null or a live frame.
    unsafe { frame.as_ref() }.map_or(std::ptr::null(), |f| &f.0.view)
}

/// Release a frame.
///
/// # Safety
/// `frame` must be null or an unreleased frame.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mnote_frame_release(frame: *mut MnoteFrame) {
    if !frame.is_null() {
        // SAFETY: created by Box::into_raw in mnote_frame_acquire, released once.
        let frame = unsafe { Box::from_raw(frame) };
        let _ = catch_unwind(std::panic::AssertUnwindSafe(move || drop(frame)));
    }
}
