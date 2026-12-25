//! From `mnote_pen_push` to the frame being available, on a document with 10k strokes.
//!
//! cargo test --release -p mnote-ffi --test latency -- --ignored --nocapture
//! Env: MNOTE_FIXTURE overrides the file (default build/fixtures/strokes-10k.rnote).

mod common;

use common::*;
use futures::executor::block_on;
use mnote_ffi::capi::MnotePenPhase::{Down, Move, Up};
use parry2d_f64::bounding_volume::BoundingVolume;
use rnote_compose::shapes::Shapeable;
use std::sync::mpsc;
use std::time::{Duration, Instant};

fn percentile(sorted: &[f64], p: f64) -> f64 {
    sorted[((sorted.len() - 1) as f64 * p).round() as usize]
}

#[test]
#[ignore = "needs a release build and the generated fixture"]
fn pen_to_frame_on_10k_strokes() {
    let path = std::env::var("MNOTE_FIXTURE").unwrap_or_else(|_| {
        format!(
            "{}/../../../../build/fixtures/strokes-10k.rnote",
            env!("CARGO_MANIFEST_DIR")
        )
    });
    let bytes = std::fs::read(&path).unwrap_or_else(|e| panic!("{path}: {e}"));
    let start = Instant::now();
    let (doc, events) = open(bytes);
    let id = doc.id();
    let (tx, frames) = mpsc::channel();
    *events.frames.lock().unwrap() = Some(tx);
    // An iPad Pro 13" canvas.
    let seq = set_camera(id, (-96.0, -96.0), 1.0, (1366.0, 1000.0));
    wait_until("the camera", || {
        Frame::acquire(id, 0).is_some_and(|f| f.view().host_camera_seq >= seq)
    });
    let first = start.elapsed();
    wait_until("all rendered", || {
        Frame::acquire(id, 0).is_some_and(|f| f.view().placeholder_count == 0)
    });
    let complete = start.elapsed();
    let images = Frame::acquire(id, 0).unwrap().view().image_count;
    println!(
        "{path}: {} strokes, {images} images in view, first frame {first:.2?}, complete {complete:.2?}",
        stroke_count(save(&doc))
    );

    // A person takes longer than this to put the pen down.
    std::thread::sleep(Duration::from_millis(200));
    let mut slow = Vec::new();
    let mut latencies = Vec::new();
    let mut down = Vec::new();
    let mut up = Vec::new();
    // 40 strokes of 60 samples, at 240 Hz.
    for stroke in 0..40u32 {
        for i in 0..60u32 {
            while frames.try_recv().is_ok() {}
            let x = 100.0 + f64::from(i) * 8.0;
            let y = 100.0 + f64::from(stroke) * 20.0 + (f64::from(i) * 0.3).sin() * 10.0;
            let phase = match i {
                0 => Down,
                59 => Up,
                _ => Move,
            };
            let pushed = Instant::now();
            let seq = push(id, &[sample(x, y, uptime(), phase)]);
            assert!(seq > 0);
            let frame = loop {
                if let Some(frame) = Frame::acquire(id, 0)
                    && frame.view().applied_command >= seq
                {
                    break frame;
                }
                frames
                    .recv_timeout(Duration::from_secs(5))
                    .expect("no frame");
            };
            let ms = pushed.elapsed().as_secs_f64() * 1e3;
            drop(frame);
            if ms > 4.0 {
                slow.push(format!("stroke {stroke} sample {i}: {ms:.1} ms"));
            }
            latencies.push(ms);
            match phase {
                Down => down.push(ms),
                Up => up.push(ms),
                _ => {}
            }
            std::thread::sleep(
                Duration::from_secs_f64(1.0 / 240.0).saturating_sub(pushed.elapsed()),
            );
        }
    }
    println!("over 4 ms: {} {slow:?}", slow.len());
    for (name, mut l) in [("all", latencies.clone()), ("down", down), ("up", up)] {
        l.sort_by(f64::total_cmp);
        println!(
            "{name:5} n={:4}  p50 {:.2} ms  p95 {:.2} ms  p99 {:.2} ms  max {:.2} ms",
            l.len(),
            percentile(&l, 0.50),
            percentile(&l, 0.95),
            percentile(&l, 0.99),
            l[l.len() - 1]
        );
    }
    latencies.sort_by(f64::total_cmp);
    assert!(
        percentile(&latencies, 0.99) < 4.0,
        "p99 over the 4 ms budget"
    );
}

/// The first stroke of a new document must meet the budget. Run alone, the first stroke of a
/// process is what counts:
/// cargo test --release -p mnote-ffi --test latency first_stroke -- --ignored --nocapture
#[test]
#[ignore = "a measurement, needs a release build"]
fn first_stroke() {
    // The app's start.
    let core = mnote_ffi::EngineCore::new();
    std::thread::sleep(Duration::from_millis(500));
    // Kept open, so that each one gets a new thread.
    let mut open_documents = Vec::new();
    for document in 0..3 {
        let events = std::sync::Arc::new(Events::default());
        let (tx, frames) = mpsc::channel();
        *events.frames.lock().unwrap() = Some(tx);
        let opened = Instant::now();
        let doc = core.new_document(None, Some(events.clone())).unwrap();
        let id = doc.id();
        let camera = set_camera(id, (-96.0, -96.0), 1.0, (1366.0, 1000.0));
        while Frame::acquire(id, 0).is_none_or(|f| f.view().host_camera_seq < camera) {
            frames
                .recv_timeout(Duration::from_secs(5))
                .expect("no frame");
        }
        println!("document {document}: first frame {:.2?}", opened.elapsed());
        // Longer than a person takes to put the pen down.
        std::thread::sleep(Duration::from_millis(200));
        let mut worst: f64 = 0.0;
        for (i, phase) in [Down, Move, Move, Up].into_iter().enumerate() {
            while frames.try_recv().is_ok() {}
            let start = Instant::now();
            let seq = push(
                id,
                &[sample(100.0 + i as f64 * 10.0, 100.0, uptime(), phase)],
            );
            while Frame::acquire(id, 0).is_none_or(|f| f.view().applied_command < seq) {
                frames
                    .recv_timeout(Duration::from_secs(5))
                    .expect("no frame");
            }
            let ms = start.elapsed().as_secs_f64() * 1e3;
            println!("document {document}: event {i} {ms:.2} ms");
            worst = worst.max(ms);
            std::thread::sleep(Duration::from_millis(8));
        }
        assert!(
            worst < 8.3,
            "document {document}: {worst:.1} ms is more than a display frame"
        );
        open_documents.push(doc);
    }
}

/// Moves of a selection of every stroke of the 10k file: translate, resize, rotate.
/// cargo test --release -p mnote-ffi --test latency edit_10k -- --ignored --nocapture
/// MNOTE_FLAT=1 measures without overlay groups.
#[test]
#[ignore = "needs a release build and the generated fixture"]
fn edit_10k_selected_strokes() {
    let path = std::env::var("MNOTE_FIXTURE").unwrap_or_else(|_| {
        format!(
            "{}/../../../../build/fixtures/strokes-10k.rnote",
            env!("CARGO_MANIFEST_DIR")
        )
    });
    let bytes = std::fs::read(&path).unwrap();
    let bounds = load(bytes.clone())
        .stroke_components
        .values()
        .fold(parry2d_f64::bounding_volume::Aabb::new_invalid(), |b, s| {
            b.merged(&s.bounds())
        });
    let groups = std::env::var_os("MNOTE_FLAT").is_none();

    let opened = Instant::now();
    let (doc, events) = open(bytes);
    let (tx, frames) = mpsc::channel();
    *events.frames.lock().unwrap() = Some(tx);
    println!("10k open: {:.0?}", opened.elapsed());
    let id = doc.id();
    doc.set_overlay_groups(groups);
    doc.set_pen_style(mnote_ffi::PenStyle::Selector);

    // The handles sit at the corners of the selection, rotation at the right edge. Each drag has
    // the camera on its handle.
    let mid = (bounds.mins + bounds.maxs) * 0.5;
    let handles = [
        ("translate", mid.x, mid.y, (0.8, 0.5)),
        (
            "resize",
            bounds.maxs.x + 9.0,
            bounds.maxs.y + 9.0,
            (0.8, 0.8),
        ),
        ("rotate", bounds.maxs.x + 9.0, mid.y, (0.0, 1.5)),
    ];
    for (name, x, y, step) in handles {
        let camera = set_camera(id, (x - 400.0, y - 300.0), 1.0, (1366.0, 1000.0));
        let selected = doc.select_all();
        wait_until("the selection", || {
            Frame::acquire(id, 0).is_some_and(|f| {
                f.view().applied_command >= selected && f.view().host_camera_seq >= camera
            })
        });
        std::thread::sleep(Duration::from_millis(500));
        // The selection may have changed its bounds by the last drag.
        let send = |i: u32, phase| {
            while frames.try_recv().is_ok() {}
            let at = (400.0 + f64::from(i) * step.0, 300.0 + f64::from(i) * step.1);
            let start = Instant::now();
            let seq = push(id, &[sample(at.0, at.1, uptime(), phase)]);
            loop {
                let acquiring = Instant::now();
                let frame = Frame::acquire(id, 0);
                let acquired = acquiring.elapsed().as_secs_f64() * 1e3;
                if let Some(f) = frame.filter(|f| f.view().applied_command >= seq) {
                    let v = f.view();
                    // SAFETY: the groups of a live frame.
                    let transform = (v.group_count > 0).then(|| unsafe { (*v.groups).transform });
                    return (
                        start.elapsed().as_secs_f64() * 1e3,
                        acquired,
                        transform,
                        v.item_count,
                        v.image_count,
                    );
                }
                frames
                    .recv_timeout(Duration::from_secs(10))
                    .expect("no frame");
            }
        };
        let down = send(0, Down);
        let mut latency = Vec::new();
        let mut acquire = Vec::new();
        let mut last = down;
        for i in 1..=120 {
            last = send(i, Move);
            latency.push(last.0);
            acquire.push(last.1);
            std::thread::sleep(Duration::from_millis(8));
        }
        let up = send(120, Up);
        for (what, mut t) in [("move to frame", latency), ("acquire", acquire)] {
            t.sort_by(f64::total_cmp);
            println!(
                "{name:9} {what:13} p50 {:.3} ms  p99 {:.3} ms  max {:.3} ms",
                percentile(&t, 0.5),
                percentile(&t, 0.99),
                t[t.len() - 1]
            );
        }
        println!(
            "{name:9} down {:.1} ms, up {:.1} ms; items {} images {} group transform {:.3?}",
            down.0, up.0, last.3, last.4, last.2
        );
        doc.undo();
        block_on(doc.flush()).unwrap();
    }
}

/// Zigzags of the eraser across the 10k file, both styles, at 240 Hz.
/// cargo test --release -p mnote-ffi --test latency erase -- --ignored --nocapture
#[test]
#[ignore = "needs a release build and the generated fixture"]
fn erase_on_10k_strokes() {
    let path = std::env::var("MNOTE_FIXTURE").unwrap_or_else(|_| {
        format!(
            "{}/../../../../build/fixtures/strokes-10k.rnote",
            env!("CARGO_MANIFEST_DIR")
        )
    });
    let bytes = std::fs::read(&path).unwrap();
    let mut failed = false;
    for style in ["trash_colliding_strokes", "split_colliding_strokes"] {
        let (doc, events) = open(bytes.clone());
        let before = stroke_count(save(&doc));
        let id = doc.id();
        let (tx, frames) = mpsc::channel();
        *events.frames.lock().unwrap() = Some(tx);
        let mut config: serde_json::Value =
            serde_json::from_str(&block_on(doc.pens_config_json()).unwrap()).unwrap();
        config["eraser_config"]["style"] = style.into();
        doc.set_pens_config_json(config.to_string()).unwrap();
        doc.set_pen_style(mnote_ffi::PenStyle::Eraser);
        let seq = set_camera(id, (-96.0, -96.0), 1.0, (1366.0, 1000.0));
        wait_until("all rendered", || {
            Frame::acquire(id, 0)
                .is_some_and(|f| f.view().host_camera_seq >= seq && f.view().placeholder_count == 0)
        });
        std::thread::sleep(Duration::from_millis(500));

        let mut latencies = Vec::new();
        // 20 passes of 120 samples, each over ground which was not erased before.
        for pass in 0..20u32 {
            for i in 0..120u32 {
                while frames.try_recv().is_ok() {}
                let x = 100.0 + f64::from(i) * 5.5;
                let y = 100.0 + f64::from(pass) * 40.0 + (f64::from(i) * 0.4).sin() * 15.0;
                let phase = match i {
                    0 => Down,
                    119 => Up,
                    _ => Move,
                };
                let pushed = Instant::now();
                let seq = push(id, &[sample(x, y, uptime(), phase)]);
                while Frame::acquire(id, 0).is_none_or(|f| f.view().applied_command < seq) {
                    frames
                        .recv_timeout(Duration::from_secs(5))
                        .expect("no frame");
                }
                latencies.push(pushed.elapsed().as_secs_f64() * 1e3);
                std::thread::sleep(
                    Duration::from_secs_f64(1.0 / 240.0).saturating_sub(pushed.elapsed()),
                );
            }
        }
        let after = stroke_count(save(&doc));
        assert_ne!(before, after, "nothing was erased");
        latencies.sort_by(f64::total_cmp);
        let p99 = percentile(&latencies, 0.99);
        println!(
            "{style}: {before} -> {after} strokes; p50 {:.2} ms  p95 {:.2} ms  p99 {p99:.2} ms  max {:.2} ms",
            percentile(&latencies, 0.50),
            percentile(&latencies, 0.95),
            latencies[latencies.len() - 1]
        );
        failed |= p99 >= 8.0;
    }
    assert!(!failed, "p99 over the 8 ms budget");
}
