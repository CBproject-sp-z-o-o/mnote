//! Times what a host does per pen event on a large document.
//!
//! cargo run --release -p rnote-engine --example pen_bench [n_strokes]
//!
//! `down`, `move` and `up` are `handle_pen_event()`, `present` is the `present()` call after each
//! event, `task` is `handle_engine_task()` for the finished background renderings.

use futures::FutureExt;
use parry2d_f64::math::Vector2;
use rnote_compose::PenEvent;
use rnote_compose::penpath::{Element, Segment};
use rnote_engine::Engine;
use rnote_engine::engine::{EngineConfig, EngineConfigShared, EngineTaskReceiver, Presentation};
use rnote_engine::pens::PenStyle;
use rnote_engine::pens::pensconfig::brushconfig::BrushStyle;
use rnote_engine::strokes::{BrushStroke, Content, Stroke};
use std::collections::HashSet;
use std::time::{Duration, Instant};

const STROKES_MEASURED: usize = 100;
const MOVES: usize = 60;
/// Moves of one long stroke, 20 s of writing at 120 Hz.
const LONG_STROKE_MOVES: usize = 2400;

#[derive(Default)]
struct Times {
    down: Vec<f64>,
    moves: Vec<f64>,
    up: Vec<f64>,
    present: Vec<f64>,
    task: Vec<f64>,
}

fn timed<T>(times: &mut Vec<f64>, f: impl FnOnce() -> T) -> T {
    let start = Instant::now();
    let result = f();
    times.push(start.elapsed().as_secs_f64() * 1000.0);
    result
}

fn element(x: f64, y: f64, i: usize) -> Element {
    let t = i as f64 * 0.35;
    Element::new(
        Vector2::new(x + i as f64 * 2.0 + 6.0 * t.cos(), y + 8.0 * t.sin()),
        0.3 + 0.4 * (t * 0.5).sin().abs(),
    )
}

/// An engine holding `n` strokes of handwriting size, 40 to a row.
fn engine_with_strokes(
    n: usize,
    brush: BrushStyle,
) -> (Engine, EngineTaskReceiver, EngineConfigShared) {
    let config = EngineConfigShared::from(EngineConfig::default());
    let mut engine = Engine::default();
    let rx = engine.take_engine_tasks_rx().unwrap();
    let _ = engine.install_config(&config, None);
    config.write().pens_config.brush_config.style = brush;
    // The strokes already in the document have the style being measured.
    let style = match brush {
        BrushStyle::Textured => rnote_compose::Style::Textured(Default::default()),
        _ => rnote_compose::Style::default(),
    };
    let strokes = (0..n)
        .map(|k| {
            let (x, y) = ((k % 40) as f64 * 38.0, (k / 40) as f64 * 28.0 + 20.0);
            let mut stroke = BrushStroke::new(element(x, y, 0), style.clone());
            // 64 curve segments, like the modeled builder leaves behind for a short word
            stroke.extend_w_segments((1..=64).map(|i| {
                let (a, mut end) = (element(x, y, (i - 1) / 4), element(x, y, i / 4));
                end.pos.x += (i % 4) as f64 * 0.1;
                Segment::QuadBezTo {
                    cp: a.pos.lerp(end.pos, 0.5),
                    end,
                }
            }));
            stroke.update_geometry();
            (Stroke::BrushStroke(stroke), None)
        })
        .collect();
    let _ = engine.camera.zoom_to(1.0);
    let _ = engine.camera_set_size(Vector2::new(1600.0, 1200.0));
    let _ = engine.camera_set_offset(Vector2::ZERO);
    let _ = engine.import_generated_content(strokes, false);
    let _ = engine.change_pen_style(PenStyle::Brush);
    let _ = engine.update_content_rendering_current_viewport();
    (engine, rx, config)
}

fn drain(engine: &mut Engine, rx: &mut EngineTaskReceiver, times: Option<&mut Vec<f64>>) {
    let mut discarded = Vec::new();
    let times = times.unwrap_or(&mut discarded);
    while let Some(Some(task)) = rx.recv().now_or_never() {
        let _ = timed(times, || engine.handle_engine_task(task));
    }
}

fn print(name: &str, mut times: Vec<f64>) {
    times.sort_by(f64::total_cmp);
    if times.is_empty() {
        return;
    }
    let at = |q: f64| times[((times.len() - 1) as f64 * q).round() as usize];
    println!(
        "  {name:8} median {:7.3} ms   p99 {:7.3} ms   max {:7.3} ms",
        at(0.5),
        at(0.99),
        at(1.0)
    );
}

fn main() {
    let n = std::env::args()
        .nth(1)
        .and_then(|a| a.parse().ok())
        .unwrap_or(10_000);
    rnote_engine::prewarm();

    for style in [BrushStyle::Solid, BrushStyle::Marker, BrushStyle::Textured] {
        let (mut engine, mut rx, _config) = engine_with_strokes(n, style);
        std::thread::sleep(Duration::from_millis(500));
        drain(&mut engine, &mut rx, None);

        let mut times = Times::default();
        let mut presentation = Presentation::default();
        let now = Instant::now();
        let mut ms = 0;
        for s in 0..STROKES_MEASURED {
            let (x, y) = (
                100.0 + (s % 8) as f64 * 160.0,
                100.0 + (s / 8) as f64 * 60.0,
            );
            for i in 0..=MOVES + 1 {
                ms += 8;
                let event_time = now + Duration::from_millis(ms);
                let element = element(x, y, i.min(MOVES));
                let modifier_keys = HashSet::new();
                let (event, list) = if i > MOVES {
                    (
                        PenEvent::Up {
                            element,
                            modifier_keys,
                        },
                        &mut times.up,
                    )
                } else {
                    (
                        PenEvent::Down {
                            element,
                            modifier_keys,
                        },
                        if i == 0 {
                            &mut times.down
                        } else {
                            &mut times.moves
                        },
                    )
                };
                let _ = timed(list, || engine.handle_pen_event(event, None, event_time));
                drain(&mut engine, &mut rx, Some(&mut times.task));
                timed(&mut times.present, || {
                    engine.present(engine.camera.viewport(), &mut presentation)
                });
            }
        }

        println!(
            "{style:?}, {n} strokes, {} images in view",
            presentation.images.len()
        );

        let mut long_move = Vec::new();
        let mut long_present = Vec::new();
        let images_before = presentation.images.len();
        for i in 0..LONG_STROKE_MOVES {
            ms += 8;
            let t = i as f64 * 0.02;
            let element = Element::new(
                Vector2::new(800.0 + 600.0 * t.cos(), 600.0 + 400.0 * (t * 1.3).sin()),
                0.5,
            );
            let event = PenEvent::Down {
                element,
                modifier_keys: HashSet::new(),
            };
            let event_time = now + Duration::from_millis(ms);
            let _ = timed(&mut long_move, || {
                engine.handle_pen_event(event, None, event_time)
            });
            drain(&mut engine, &mut rx, None);
            timed(&mut long_present, || {
                engine.present(engine.camera.viewport(), &mut presentation)
            });
        }
        println!(
            "  long stroke of {LONG_STROKE_MOVES} moves: {} images",
            presentation.images.len() - images_before
        );
        print("l.move", long_move);
        print("l.pres", long_present);
        print("down", times.down);
        print("move", times.moves);
        print("up", times.up);
        print("present", times.present);
        print("task", times.task);
    }
}
