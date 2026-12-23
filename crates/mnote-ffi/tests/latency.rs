//! From `mnote_pen_push` to the frame being available, on a document with 10k strokes.
//!
//! cargo test --release -p mnote-ffi --test latency -- --ignored --nocapture
//! Env: MNOTE_FIXTURE overrides the file (default build/fixtures/strokes-10k.rnote).

mod common;

use common::*;
use mnote_ffi::capi::MnotePenPhase::{Down, Move, Up};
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
        "{path}: {} strokes, {images} images in view, first frame {first:.0?}, complete {complete:.0?}",
        stroke_count(save(&doc))
    );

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
            latencies.push(ms);
            match phase {
                Down => down.push(ms),
                Up => up.push(ms),
                _ => {}
            }
            std::thread::sleep(Duration::from_secs_f64(1.0 / 240.0).saturating_sub(pushed.elapsed()));
        }
    }
    for (name, mut l) in [("all", latencies), ("down", down), ("up", up)] {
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
}
