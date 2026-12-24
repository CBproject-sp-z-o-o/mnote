//! Input a careless or broken host could send, and calls which must not block.

mod common;

use common::*;
use futures::executor::block_on;
use mnote_ffi::capi::MnotePenPhase::{Down, Move, Up};
use mnote_ffi::capi::MnoteTool;
use mnote_ffi::{
    DocPoint, DocumentDelegate, EngineCore, ExportSpec, MnoteError, StateChange, UiState,
};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, mpsc};
use std::time::{Duration, Instant};

/// Runs `f`, failing instead of hanging.
fn within<T: Send + 'static>(secs: u64, what: &str, f: impl FnOnce() -> T + Send + 'static) -> T {
    let (tx, rx) = mpsc::channel();
    std::thread::spawn(move || {
        let _ = tx.send(f());
    });
    rx.recv_timeout(Duration::from_secs(secs))
        .unwrap_or_else(|_| panic!("{what} hangs"))
}

/// Pixels per document unit of the first image.
fn image_scale(frame: &Frame) -> Option<f64> {
    let v = frame.view();
    if v.image_count == 0 || v.placeholder_count > 0 {
        return None;
    }
    // SAFETY: a live frame with at least one image.
    let image = unsafe { &*v.images };
    let q = image.quad;
    Some(f64::from(image.width) / (q[2] - q[0]).hypot(q[3] - q[1]))
}

/// A zoom which the engine's temporary zoom cannot represent exactly on top of `committed`.
fn inexact_zoom(committed: f64) -> f64 {
    (150..400)
        .map(|i| f64::from(i) * 0.01)
        .find(|z| committed * (z / committed) != *z)
        .expect("such a zoom exists")
}

#[test]
fn panning_at_an_unchanged_zoom_renders_it_and_is_not_news() {
    let (doc, _) = new_document();
    let id = doc.id();
    set_camera(id, (0.0, 0.0), 1.0, (800.0, 600.0));
    let seq = draw_stroke(id, (100.0, 100.0));
    settled_frame(id, seq);

    set_camera(id, (0.0, 0.0), 1.3, (800.0, 600.0));
    std::thread::sleep(Duration::from_millis(700));
    let zoom = inexact_zoom(1.3);
    let revision = Frame::acquire(id, 0).unwrap().view().camera_revision;

    // A pan after the zoom: the same zoom every display frame.
    let start = Instant::now();
    let mut offset = 0.0;
    while start.elapsed() < Duration::from_millis(1500) {
        offset += 0.5;
        set_camera(id, (offset, 0.0), zoom, (800.0, 600.0));
        std::thread::sleep(Duration::from_millis(16));
    }
    let scale = Frame::acquire(id, 0).and_then(|f| image_scale(&f)).unwrap();
    assert!(
        (scale - zoom * 2.0).abs() < zoom * 0.05,
        "still rendered at {scale} while panning at zoom {zoom}"
    );
    std::thread::sleep(Duration::from_millis(700));
    let frame = Frame::acquire(id, 0).unwrap();
    assert_eq!(frame.view().camera_revision, revision);
}

fn strokes(doc: &mnote_ffi::DocumentHandle) -> usize {
    stroke_count(save(doc))
}

#[test]
fn a_bad_sample_loses_neither_its_batch_nor_the_pen_up() {
    let (doc, _) = new_document();
    let id = doc.id();
    let t = uptime();

    // Mice and fingers have no pressure.
    let mut mouse = [
        sample(10.0, 10.0, t, Down),
        sample(60.0, 40.0, t + 0.05, Move),
        sample(90.0, 60.0, t + 0.1, Up),
    ];
    for s in &mut mouse {
        s.tool = MnoteTool::Mouse as u8;
        s.pressure = f64::NAN;
    }
    assert!(push(id, &mouse) > 0);
    assert_eq!(strokes(&doc), 1);

    // Broken values in the middle and at the end.
    let mut pen = [
        sample(10.0, 100.0, t + 1.0, Down),
        sample(f64::NAN, 110.0, t + 1.05, Move),
        sample(80.0, 130.0, f64::NAN, Move),
        sample(f64::INFINITY, f64::NAN, t + 1.15, Up),
    ];
    pen[0].pressure = f64::NAN;
    assert!(push(id, &pen) > 0);
    // The pen is up: this is a stroke of its own.
    push(
        id,
        &[
            sample(10.0, 200.0, t + 2.0, Down),
            sample(90.0, 220.0, t + 2.1, Up),
        ],
    );
    assert_eq!(strokes(&doc), 3);
}

#[test]
fn large_batches_are_taken_whole() {
    let (doc, _) = new_document();
    let id = doc.id();
    let t = uptime() - 30.0;
    let samples: Vec<_> = (0..10_000)
        .map(|i| {
            let phase = match i {
                0 => Down,
                9_999 => Up,
                _ => Move,
            };
            sample(
                20.0 + f64::from(i) * 0.05,
                300.0,
                t + f64::from(i) * 0.002,
                phase,
            )
        })
        .collect();
    assert!(push(id, &samples) > 0);
    assert_eq!(strokes(&doc), 1);
}

#[test]
fn huge_coordinates_do_not_hang_the_page_calls() {
    let (doc, _) = new_document();
    let id = doc.id();
    set_camera(id, (1e300, -1e300), 1.0, (1e300, 1e300));
    let t = uptime();
    push(
        id,
        &[
            sample(1e300, 1e300, t, Down),
            sample(-1e300, -1e300, t + 0.1, Up),
        ],
    );
    doc.insert_text(
        "far away".into(),
        Some(DocPoint {
            x: 1e300,
            y: f64::NAN,
        }),
    );

    let handle = Arc::clone(&doc);
    within(10, "a page call", move || {
        // Either an answer or an error, in time.
        let _ = block_on(handle.page_bounds());
        let _ = block_on(handle.thumbnail(128, None));
        let _ = block_on(handle.thumbnail(128, Some(0)));
        let _ = block_on(handle.export(ExportSpec::Pages { prefs_json: None }));
        let _ = block_on(handle.export(ExportSpec::Document {
            title: "t".into(),
            prefs_json: None,
        }));
    });
}

#[test]
fn a_document_of_countless_pages_is_refused() {
    let config = r#"{"document":{"format":{"width":1.0,"height":1.0}}}"#;
    let doc = EngineCore::new()
        .new_document(Some(config.into()), None)
        .unwrap();
    let t = uptime();
    push(
        doc.id(),
        &[
            sample(10.0, 10.0, t, Down),
            sample(500.0, 500.0, t + 0.1, Up),
        ],
    );
    let result = within(10, "page_bounds", move || block_on(doc.page_bounds()));
    assert!(
        matches!(result, Err(MnoteError::InvalidInput { .. })),
        "{result:?}"
    );
}

/// Keeps the engine thread busy in the callback for its first command.
#[derive(Default)]
struct Slow {
    entered: AtomicBool,
}

impl DocumentDelegate for Slow {
    fn frame_ready(&self) {}
    fn state_changed(&self, _change: StateChange, state: UiState) {
        if state.applied_command > 0 && !self.entered.swap(true, Ordering::SeqCst) {
            std::thread::sleep(Duration::from_millis(800));
        }
    }
    fn error(&self, _message: String) {}
    fn poisoned(&self, _message: String) {}
}

fn busy_document() -> Arc<mnote_ffi::DocumentHandle> {
    let slow = Arc::new(Slow::default());
    let doc = EngineCore::new()
        .new_document(None, Some(slow.clone()))
        .unwrap();
    doc.select_all();
    wait_until("the callback", || slow.entered.load(Ordering::SeqCst));
    doc
}

#[test]
fn every_close_waits_for_the_engine() {
    let doc = busy_document();
    let first = Arc::clone(&doc);
    let first = std::thread::spawn(move || first.close());
    std::thread::sleep(Duration::from_millis(50));
    let start = Instant::now();
    doc.close();
    assert!(
        start.elapsed() > Duration::from_millis(400),
        "the second close returned after {:?}",
        start.elapsed()
    );
    first.join().unwrap();
}

#[test]
fn releasing_a_busy_document_does_not_block() {
    let doc = busy_document();
    let id = doc.id();
    let start = Instant::now();
    drop(doc);
    assert!(
        start.elapsed() < Duration::from_millis(100),
        "release took {:?}",
        start.elapsed()
    );
    assert_eq!(set_camera(id, (0.0, 0.0), 1.0, (10.0, 10.0)), 0);
}
