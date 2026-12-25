//! What a host does: push samples, take frames, save.
#![allow(dead_code)]

use futures::executor::block_on;
use mnote_ffi::capi::{self, MnotePenPhase, MnotePenSample, MnoteTool};
use mnote_ffi::frame::{MnoteCamera, MnoteFrame, MnoteFrameView};
use mnote_ffi::{DocumentDelegate, DocumentHandle, EngineCore, FileKind, StateChange, UiState};
use rnote_engine::engine::EngineSnapshot;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, mpsc};
use std::time::{Duration, Instant};

pub const FILES: [&str; 6] = [
    "v0-5-5-test.rnote",
    "v0-5-13-test.rnote",
    "v0-6-0-test.rnote",
    "v0-9-0-test.rnote",
    "v0-14-2-test.rnote",
    "v0-15-0-test.rnote",
];

pub fn test_file(name: &str) -> Vec<u8> {
    let path = format!(
        "{}/../../misc/file-tests/{name}",
        env!("CARGO_MANIFEST_DIR")
    );
    std::fs::read(path).unwrap()
}

#[derive(Default)]
pub struct Events {
    pub errors: Mutex<Vec<String>>,
    pub poisoned: Mutex<Vec<String>>,
    pub states: AtomicU64,
    pub frames: Mutex<Option<mpsc::Sender<()>>>,
}

impl DocumentDelegate for Events {
    fn frame_ready(&self) {
        if let Some(tx) = self.frames.lock().unwrap().as_ref() {
            let _ = tx.send(());
        }
    }
    fn state_changed(&self, _change: StateChange, _state: UiState) {
        self.states.fetch_add(1, Ordering::Relaxed);
    }
    fn error(&self, message: String) {
        self.errors.lock().unwrap().push(message);
    }
    fn poisoned(&self, message: String) {
        self.poisoned.lock().unwrap().push(message);
    }
}

pub fn new_document() -> (Arc<DocumentHandle>, Arc<Events>) {
    let events = Arc::new(Events::default());
    let doc = EngineCore::new()
        .new_document(None, Some(events.clone()))
        .unwrap();
    (doc, events)
}

pub fn open(bytes: Vec<u8>) -> (Arc<DocumentHandle>, Arc<Events>) {
    let events = Arc::new(Events::default());
    let doc =
        block_on(EngineCore::new().open(bytes, FileKind::Rnote, None, Some(events.clone()), false))
            .unwrap();
    (doc, events)
}

/// An owned frame.
pub struct Frame(*mut MnoteFrame);

impl Frame {
    pub fn acquire(doc: u64, last_seq: u64) -> Option<Self> {
        let frame = capi::mnote_frame_acquire(doc, last_seq);
        (!frame.is_null()).then_some(Self(frame))
    }

    pub fn view(&self) -> &MnoteFrameView {
        // SAFETY: the frame is unreleased.
        unsafe { &*capi::mnote_frame_view(self.0) }
    }

    /// Read everything the view points to.
    pub fn checksum(&self) -> u64 {
        let v = self.view();
        let mut sum = 0u64;
        // SAFETY: pointers and counts of a live frame.
        unsafe {
            for i in 0..v.image_count {
                let image = &*v.images.add(i);
                assert_eq!(image.len, image.width as usize * image.height as usize * 4);
                sum += std::slice::from_raw_parts(image.data, image.len)
                    .iter()
                    .map(|b| u64::from(*b))
                    .sum::<u64>();
            }
            for i in 0..v.item_count {
                let item = &*v.items.add(i);
                assert!(item.path_start + item.path_len <= v.path_count);
                assert!(item.dash_start + item.dash_len <= v.dash_count);
            }
        }
        sum
    }
}

impl Drop for Frame {
    fn drop(&mut self) {
        // SAFETY: released once.
        unsafe { capi::mnote_frame_release(self.0) }
    }
}

pub fn set_camera(doc: u64, offset: (f64, f64), zoom: f64, size: (f64, f64)) -> u64 {
    let camera = MnoteCamera {
        offset_x: offset.0,
        offset_y: offset.1,
        zoom,
        scale_factor: 2.0,
        width: size.0,
        height: size.1,
    };
    // SAFETY: a valid reference.
    unsafe { capi::mnote_camera_set(doc, &camera) }
}

/// Seconds since boot, as event timestamps.
pub fn uptime() -> f64 {
    unsafe extern "C" {
        fn clock_gettime_nsec_np(clock_id: u32) -> u64;
    }
    // SAFETY: no preconditions.
    unsafe { clock_gettime_nsec_np(8) as f64 * 1e-9 }
}

pub fn sample(x: f64, y: f64, time_s: f64, phase: MnotePenPhase) -> MnotePenSample {
    MnotePenSample {
        time_s,
        x,
        y,
        pressure: 0.6,
        tilt_x: 0.0,
        tilt_y: 0.0,
        phase: phase as u8,
        tool: MnoteTool::Pen as u8,
        modifiers: 0,
    }
}

pub fn push(doc: u64, samples: &[MnotePenSample]) -> u64 {
    // SAFETY: a valid slice.
    unsafe { capi::mnote_pen_push(doc, samples.as_ptr(), samples.len()) }
}

/// One stroke from `from`, pushed like input events arrive. Returns the last command number.
pub fn draw_stroke(doc: u64, from: (f64, f64)) -> u64 {
    let t = uptime();
    let at = |i: u32, phase| {
        sample(
            from.0 + f64::from(i) * 6.0,
            from.1 + (f64::from(i) * 0.4).sin() * 20.0,
            t + f64::from(i) * 0.008,
            phase,
        )
    };
    push(doc, &[at(0, MnotePenPhase::Down)]);
    for i in 1..20 {
        push(doc, &[at(i, MnotePenPhase::Move)]);
    }
    push(doc, &[at(20, MnotePenPhase::Up)])
}

pub fn save(doc: &DocumentHandle) -> Vec<u8> {
    block_on(doc.save("test.rnote".into())).unwrap().data
}

/// Read the saved bytes with the engine itself.
pub fn load(bytes: Vec<u8>) -> EngineSnapshot {
    block_on(EngineSnapshot::load_from_rnote_bytes(bytes)).unwrap()
}

pub fn stroke_count(bytes: Vec<u8>) -> usize {
    load(bytes).stroke_components.len()
}

pub fn wait_until(what: &str, mut done: impl FnMut() -> bool) {
    let start = Instant::now();
    while !done() {
        assert!(
            start.elapsed() < Duration::from_secs(30),
            "timed out: {what}"
        );
        std::thread::sleep(Duration::from_millis(2));
    }
}

/// The newest frame which contains command `seq` and has no strokes left to render.
pub fn settled_frame(doc: u64, seq: u64) -> Frame {
    let mut found = None;
    wait_until("a settled frame", || {
        found = Frame::acquire(doc, 0)
            .filter(|f| f.view().applied_command >= seq && f.view().placeholder_count == 0);
        found.is_some()
    });
    found.unwrap()
}
