//! Times editing a large document, as a host would drive it.
//!
//! cargo run --release -p rnote-engine --example edit_bench [n_strokes..]
//!
//! Environment: `MOVES` sets the number of move events of the drags (default 120),
//! `OPEN_ONLY` stops after opening.

use futures::FutureExt;
use futures::executor::block_on;
use parry2d_f64::bounding_volume::{Aabb, BoundingVolume};
use parry2d_f64::math::Vector2;
use rnote_compose::PenEvent;
use rnote_compose::penpath::{Element, Segment};
use rnote_compose::shapes::Shapeable;
use rnote_engine::Engine;
use rnote_engine::engine::{
    EngineConfig, EngineConfigShared, EngineSnapshot, EngineTaskReceiver, Presentation,
};
use rnote_engine::pens::PenStyle;
use rnote_engine::pens::pensconfig::eraserconfig::EraserStyle;
use rnote_engine::strokes::resize::ImageSizeOption;
use rnote_engine::strokes::{BrushStroke, Content, Stroke};
use std::collections::HashSet;
use std::time::{Duration, Instant};

fn ms(start: Instant) -> f64 {
    start.elapsed().as_secs_f64() * 1000.0
}

fn element(x: f64, y: f64, i: usize) -> Element {
    let t = i as f64 * 0.35;
    Element::new(
        Vector2::new(x + i as f64 * 2.0 + 6.0 * t.cos(), y + 8.0 * t.sin()),
        0.5,
    )
}

/// `n` strokes of handwriting size, 40 to a row, 64 curve segments each.
fn strokes(
    n: usize,
) -> Vec<(
    Stroke,
    Option<rnote_engine::store::chrono_comp::StrokeLayer>,
)> {
    (0..n)
        .map(|k| {
            let (x, y) = ((k % 40) as f64 * 38.0, (k / 40) as f64 * 28.0 + 40.0);
            let mut stroke = BrushStroke::new(element(x, y, 0), Default::default());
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
        .collect()
}

struct Bench {
    engine: Engine,
    rx: EngineTaskReceiver,
    config: EngineConfigShared,
    presentation: Presentation,
    time: Instant,
}

impl Bench {
    fn new() -> Self {
        let config = EngineConfigShared::from(EngineConfig::default());
        let mut engine = Engine::default();
        let rx = engine.take_engine_tasks_rx().unwrap();
        let _ = engine.install_config(&config, None);
        let _ = engine.camera.zoom_to(1.0);
        let _ = engine.camera_set_size(Vector2::new(1600.0, 1200.0));
        Self {
            engine,
            rx,
            config,
            presentation: Presentation::default(),
            time: Instant::now(),
        }
    }

    /// Handle the tasks that have arrived.
    fn tasks(&mut self) {
        while let Some(Some(task)) = self.rx.recv().now_or_never() {
            let _ = self.engine.handle_engine_task(task);
        }
    }

    fn present(&mut self) {
        let viewport = self.engine.camera.viewport();
        self.engine.present(viewport, &mut self.presentation);
    }

    /// Wait for the renderings in view. Returns whether they all arrived.
    fn settle(&mut self) -> bool {
        let start = Instant::now();
        loop {
            self.tasks();
            self.present();
            if self.presentation.placeholders.is_empty() {
                return true;
            }
            if start.elapsed() > Duration::from_secs(60) {
                return false;
            }
            std::thread::sleep(Duration::from_millis(1));
        }
    }

    fn pen(&mut self, pos: Vector2, down: bool) -> f64 {
        self.time += Duration::from_millis(8);
        let element = Element::new(pos, 0.5);
        let modifier_keys = HashSet::new();
        let event = if down {
            PenEvent::Down {
                element,
                modifier_keys,
            }
        } else {
            PenEvent::Up {
                element,
                modifier_keys,
            }
        };
        let start = Instant::now();
        let _ = self.engine.handle_pen_event(event, None, self.time);
        ms(start)
    }

    /// Drag from `from` by `step` per event and report the move and release times.
    fn drag(&mut self, name: &str, from: Vector2, step: Vector2, moves: usize) {
        self.pen(from, true);
        let (mut events, mut presents) = (Vec::new(), Vec::new());
        let mut pos = from;
        for _ in 0..moves {
            pos += step;
            events.push(self.pen(pos, true));
            self.tasks();
            let start = Instant::now();
            self.present();
            presents.push(ms(start));
        }
        let release = self.pen(pos, false);
        print(&format!("{name} move"), events);
        print(&format!("{name} present"), presents);
        print(&format!("{name} release"), vec![release]);
        self.settle();
    }

    fn command(&mut self, name: &str, f: impl FnOnce(&mut Engine)) {
        let start = Instant::now();
        f(&mut self.engine);
        let command = ms(start);
        let start = Instant::now();
        self.present();
        print(name, vec![command]);
        print(&format!("{name} present"), vec![ms(start)]);
        self.settle();
    }

    /// The bounds of all strokes.
    fn content(&self) -> Aabb {
        self.engine
            .take_snapshot()
            .stroke_components
            .values()
            .fold(Aabb::new_invalid(), |acc, s| acc.merged(&s.bounds()))
    }
}

fn print(name: &str, mut times: Vec<f64>) {
    times.sort_by(f64::total_cmp);
    let at = |q: f64| times[((times.len() - 1) as f64 * q).round() as usize];
    println!(
        "  {name:24} median {:9.3}  p99 {:9.3}  max {:9.3}",
        at(0.5),
        at(0.99),
        at(1.0)
    );
}

fn run(n: usize, moves: usize) {
    println!("{n} strokes");
    let bytes = {
        let mut bench = Bench::new();
        let _ = bench.engine.import_generated_content(strokes(n), false);
        let _ = bench.engine.change_pen_style(PenStyle::Brush);
        block_on(bench.engine.save_as_rnote_bytes("bench.rnote".to_string()))
            .unwrap()
            .unwrap()
    };

    let mut bench = Bench::new();
    let start = Instant::now();
    let snapshot = block_on(EngineSnapshot::load_from_rnote_bytes(bytes)).unwrap();
    print("open: parse", vec![ms(start)]);
    let import = Instant::now();
    let _ = bench.engine.load_snapshot(snapshot);
    print("open: load_snapshot", vec![ms(import)]);
    let render = Instant::now();
    bench.settle();
    print("open: first renderings", vec![ms(render)]);
    print("open: total", vec![ms(start)]);
    if std::env::var_os("OPEN_ONLY").is_some() {
        return;
    }

    bench.command("save: take_snapshot", |e| {
        std::hint::black_box(e.take_snapshot());
    });
    bench.command("save: bytes", |e| {
        block_on(e.save_as_rnote_bytes("bench.rnote".to_string()))
            .unwrap()
            .unwrap();
    });

    for style in [
        EraserStyle::TrashCollidingStrokes,
        EraserStyle::SplitCollidingStrokes,
    ] {
        bench.config.write().pens_config.eraser_config.style = style;
        let _ = bench.engine.change_pen_style(PenStyle::Eraser);
        let start = match style {
            EraserStyle::TrashCollidingStrokes => Vector2::new(40.0, 40.0),
            EraserStyle::SplitCollidingStrokes => Vector2::new(600.0, 40.0),
        };
        let mut events = Vec::new();
        for i in 0..moves {
            // across the rows of strokes
            let pos = start + Vector2::new(9.0 * i as f64, 6.0 * i as f64);
            events.push(bench.pen(pos, true));
            bench.tasks();
            bench.present();
        }
        events.push(bench.pen(start, false));
        print(&format!("erase {style:?}"), events);
    }
    bench.command("select all", |e| {
        let _ = e.select_all_strokes();
    });
    let content = bench.content();
    // inside the selection, in view
    bench.drag(
        "drag",
        Vector2::new(400.0, 400.0),
        Vector2::new(2.0, 1.5),
        moves,
    );
    let content = content.translated(Vector2::new(2.0, 1.5) * moves as f64);
    bench.drag(
        "resize",
        content.mins - Vector2::splat(9.0),
        Vector2::new(-0.4, -0.3),
        moves,
    );
    let content = bench.content();
    bench.drag(
        "rotate",
        Vector2::new(content.maxs.x + 9.0, content.center().y),
        Vector2::new(0.0, 8.0),
        moves,
    );
    bench.command("recolour", |e| {
        let _ = e.change_selection_stroke_colors(rnote_compose::Color::new(1.0, 0.0, 0.0, 1.0));
    });
    let selection = bench.engine.extract_selection_content();
    bench.command("paste", |e| {
        let _ = e.insert_stroke_content(
            selection.expect("strokes are selected"),
            Vector2::new(100.0, 100.0),
            ImageSizeOption::RespectOriginalSize,
        );
    });
    bench.command("undo paste", |e| {
        let _ = e.undo(Instant::now());
    });
    bench.command("select all again", |e| {
        let _ = e.select_all_strokes();
    });
    bench.command("duplicate", |e| {
        let _ = e.duplicate_selection();
    });
    bench.command("delete", |e| {
        let _ = e.trash_selection();
    });
    bench.command("undo", |e| {
        let _ = e.undo(Instant::now());
    });
    bench.command("redo", |e| {
        let _ = e.redo(Instant::now());
    });
    bench.command("undo again", |e| {
        let _ = e.undo(Instant::now());
    });
    bench.command("deselect all", |e| {
        let _ = e.deselect_all_strokes();
    });
}

fn main() {
    rnote_engine::prewarm();
    let moves = std::env::var("MOVES")
        .ok()
        .and_then(|m| m.parse().ok())
        .unwrap_or(120);
    let mut sizes = std::env::args()
        .skip(1)
        .filter_map(|a| a.parse().ok())
        .collect::<Vec<usize>>();
    if sizes.is_empty() {
        sizes = vec![1_000, 10_000, 50_000];
    }
    for n in sizes {
        run(n, moves);
    }
}
