//! The engine as a GPU host uses it: load, present, pen events, undo, save.

use futures::FutureExt;
use futures::executor::block_on;
use parry2d_f64::bounding_volume::BoundingVolume;
use parry2d_f64::math::Vector2;
use rnote_compose::builders::PenPathBuilderType;
use rnote_compose::overlay::DisplayItem;
use rnote_compose::penpath::{Element, Segment};
use rnote_compose::shapes::Shapeable;
use rnote_compose::shapes::{Line, Shape};
use rnote_compose::{Color, PenEvent};
use rnote_engine::document::Layout;
use rnote_engine::engine::{
    Blend, EngineConfig, EngineConfigShared, EngineSnapshot, EngineTask, EngineTaskReceiver,
    ImageDraw, ImageId, Presentation,
};
use rnote_engine::pens::PenStyle;
use rnote_engine::pens::pensconfig::brushconfig::BrushStyle;
use rnote_engine::pens::pensconfig::eraserconfig::EraserStyle;
use rnote_engine::strokes::{BrushStroke, Content, ShapeStroke, Stroke};
use rnote_engine::{Engine, SelectionCollision};
use std::collections::{BTreeSet, HashSet};
use std::time::{Duration, Instant};

const FILES: [&str; 6] = [
    "v0-5-5-test.rnote",
    "v0-5-13-test.rnote",
    "v0-6-0-test.rnote",
    "v0-9-0-test.rnote",
    "v0-14-2-test.rnote",
    "v0-15-0-test.rnote",
];

fn file(name: &str) -> Vec<u8> {
    let path = format!(
        "{}/../../misc/file-tests/{name}",
        env!("CARGO_MANIFEST_DIR")
    );
    std::fs::read(path).unwrap()
}

/// Load the file with a camera that sees the whole document.
fn load(bytes: Vec<u8>) -> (Engine, EngineTaskReceiver) {
    let snapshot = block_on(EngineSnapshot::load_from_rnote_bytes(bytes)).unwrap();
    let mut engine = Engine::default();
    let rx = engine.take_engine_tasks_rx().unwrap();
    let _ = engine.load_snapshot(snapshot);
    let bounds = engine.document.bounds();
    let _ = engine.camera.zoom_to(1.0);
    let _ = engine.camera_set_size(bounds.extents() + Vector2::splat(4000.0));
    let _ = engine.camera_set_offset(bounds.mins - Vector2::splat(1000.0));
    // Drop the renderings that load_snapshot() started for the camera of the file.
    let _ = engine.clear_rendering();
    let _ = engine.update_content_rendering_current_viewport();
    (engine, rx)
}

/// Process engine tasks until everything in view is rendered.
fn settle(engine: &mut Engine, rx: &mut EngineTaskReceiver) -> Presentation {
    let mut presentation = Presentation::default();
    loop {
        engine.present(engine.camera.viewport(), &mut presentation);
        if presentation.placeholders.is_empty() {
            return presentation;
        }
        let task = next_task(rx, Duration::from_secs(20)).expect("placeholders are stuck");
        let _ = engine.handle_engine_task(task);
    }
}

fn next_task(rx: &mut EngineTaskReceiver, timeout: Duration) -> Option<EngineTask> {
    let start = Instant::now();
    loop {
        if let Some(task) = rx.recv().now_or_never() {
            return task;
        }
        if start.elapsed() > timeout {
            return None;
        }
        std::thread::sleep(Duration::from_millis(2));
    }
}

/// Process all engine tasks, including the ones of renderings that are still running.
fn drain(engine: &mut Engine, rx: &mut EngineTaskReceiver) {
    while let Some(task) = next_task(rx, Duration::from_millis(300)) {
        let _ = engine.handle_engine_task(task);
    }
}

/// An empty engine drawing solid black strokes that follow the input points.
fn brush_engine() -> (Engine, EngineTaskReceiver, EngineConfigShared) {
    let config = EngineConfigShared::from(EngineConfig::default());
    let mut engine = Engine::default();
    let rx = engine.take_engine_tasks_rx().unwrap();
    let _ = engine.install_config(&config, None);
    config.write().pens_config.brush_config.builder_type = PenPathBuilderType::Simple;
    (engine, rx, config)
}

/// Whether any image has a mostly opaque (premultiplied) pixel satisfying `f`.
fn has_pixel(presentation: &Presentation, f: impl Fn(&[u8]) -> bool) -> bool {
    presentation
        .images
        .iter()
        .any(|i| i.data.as_chunks::<4>().0.iter().any(|p| p[3] > 100 && f(p)))
}

#[test]
fn redo_restores_pages_grown_by_an_import() {
    let mut engine = Engine::default();
    let _rx = engine.take_engine_tasks_rx().unwrap();
    let _ = engine.set_doc_layout(Layout::FixedSize);
    let page = engine.document.config.format.height();
    let _ = engine.doc_add_page_fixed_size();

    let shape = ShapeStroke::new(
        Shape::Line(Line {
            start: Vector2::new(10.0, page * 3.5),
            end: Vector2::new(100.0, page * 3.5),
        }),
        Default::default(),
    );
    let _ = engine.import_generated_content(vec![(Stroke::ShapeStroke(shape), None)], false);
    assert_eq!(engine.document.height, page * 4.0);
    let _ = engine.undo(Instant::now());
    assert_eq!(engine.document.height, page * 2.0);
    let _ = engine.redo(Instant::now());
    assert_eq!(engine.document.height, page * 4.0);
}

#[test]
fn zoom_while_rendering_leaves_no_placeholders() {
    let (mut engine, mut rx) = load(file("v0-15-0-test.rnote"));
    // The renderings spawned by load() are still running.
    let _ = engine.camera.zoom_to(2.0);
    let _ = engine.update_content_rendering_current_viewport();
    drain(&mut engine, &mut rx);
    let _ = engine.update_content_rendering_current_viewport();
    assert!(!settle(&mut engine, &mut rx).images.is_empty());
}

#[test]
fn failed_rendering_is_retried() {
    let mut engine = Engine::default();
    let mut rx = engine.take_engine_tasks_rx().unwrap();
    let _ = engine.camera_set_size(Vector2::new(60_000.0, 600.0));
    // Wider than the largest possible cairo surface.
    let shape = ShapeStroke::new(
        Shape::Line(Line {
            start: Vector2::new(0.0, 10.0),
            end: Vector2::new(50_000.0, 10.0),
        }),
        Default::default(),
    );
    let _ = engine.import_generated_content(vec![(Stroke::ShapeStroke(shape), None)], false);

    for _ in 0..2 {
        let _ = engine.update_content_rendering_current_viewport();
        let task = next_task(&mut rx, Duration::from_secs(10)).expect("no task for the failure");
        let _ = engine.handle_engine_task(task);
    }
}

#[test]
fn renderings_of_old_content_are_discarded() {
    let (mut engine, mut rx, _config) = brush_engine();
    let now = Instant::now();
    pen(&mut engine, Vector2::new(50.0, 100.0), true, now);
    pen(&mut engine, Vector2::new(150.0, 100.0), true, now);
    pen(&mut engine, Vector2::new(150.0, 100.0), false, now);
    // The rendering of the black stroke has finished, but its result is not handled yet.
    std::thread::sleep(Duration::from_millis(200));

    let _ = engine.change_pen_style(PenStyle::Selector);
    let _ = engine.select_all_strokes();
    let _ = engine.change_selection_stroke_colors(Color::new(1.0, 0.0, 0.0, 1.0));
    drain(&mut engine, &mut rx);
    let red = |p: &[u8]| p[0] > 100 && p[1] < 30;
    let black = |p: &[u8]| p[0] < 30 && p[1] < 30;
    let recoloured = settle(&mut engine, &mut rx);
    assert!(has_pixel(&recoloured, red), "recolouring was lost");
    assert!(!has_pixel(&recoloured, black));

    // The same for undo: the rendering of the green stroke is in flight.
    let _ = engine.change_selection_stroke_colors(Color::new(0.0, 1.0, 0.0, 1.0));
    std::thread::sleep(Duration::from_millis(200));
    let _ = engine.undo(Instant::now());
    drain(&mut engine, &mut rx);
    let undone = settle(&mut engine, &mut rx);
    assert!(has_pixel(&undone, red), "undo was lost");
}

#[test]
fn zoom_during_a_stroke_keeps_the_live_ink() {
    let (mut engine, mut rx, _config) = brush_engine();
    let now = Instant::now();
    let at = |i: u64| Vector2::new(20.0 + 4.0 * i as f64, 100.0);
    for i in 0..30 {
        pen(&mut engine, at(i), true, now);
    }
    let _ = engine.handle_engine_task(EngineTask::Zoom(2.0));
    std::thread::sleep(Duration::from_millis(200));
    for i in 30..60 {
        pen(&mut engine, at(i), true, now);
    }
    drain(&mut engine, &mut rx);

    let mut presentation = Presentation::default();
    engine.present(engine.camera.viewport(), &mut presentation);
    let right = presentation
        .images
        .iter()
        .flat_map(|i| i.quad)
        .fold(0.0, |acc: f64, p| acc.max(p.x));
    assert!(right > at(58).x, "ink ends at {right}");
}

#[test]
fn removing_a_page_modifies_the_store() {
    let mut engine = Engine::default();
    let _rx = engine.take_engine_tasks_rx().unwrap();
    let _ = engine.set_doc_layout(Layout::FixedSize);
    let _ = engine.doc_add_page_fixed_size();
    assert!(engine.doc_remove_page_fixed_size().store_modified);
}

#[test]
fn pen_up_time_does_not_grow_with_the_document() {
    let pen_up_with = |n: usize| {
        let (mut engine, _rx, _config) = brush_engine();
        let strokes = (0..n)
            .map(|k| {
                let y = 20.0 + k as f64 * 0.2;
                let mut stroke =
                    BrushStroke::new(Element::new(Vector2::new(10.0, y), 0.5), Default::default());
                stroke.extend_w_segments((1..64).map(|i| {
                    let end = Element::new(Vector2::new(10.0 + i as f64, y), 0.5);
                    Segment::CubBezTo {
                        cp1: end.pos - Vector2::new(0.6, 0.2),
                        cp2: end.pos - Vector2::new(0.3, -0.2),
                        end,
                    }
                }));
                (Stroke::BrushStroke(stroke), None)
            })
            .collect();
        let _ = engine.import_generated_content(strokes, false);
        let _ = engine.change_pen_style(PenStyle::Brush);

        let mut times: Vec<Duration> = (0..9)
            .map(|i| {
                let pos = Vector2::new(20.0 + i as f64, 30.0);
                let now = Instant::now();
                pen(&mut engine, pos, true, now);
                let start = Instant::now();
                pen(&mut engine, pos, false, now);
                start.elapsed()
            })
            .collect();
        times.sort();
        times[times.len() / 2]
    };

    let (small, large) = (pen_up_with(100), pen_up_with(8000));
    assert!(
        large < small * 4 + Duration::from_millis(15),
        "{small:?} -> {large:?}"
    );
}

#[test]
fn long_strokes_are_consolidated() {
    let (mut engine, mut rx, config) = brush_engine();
    let mut presentation = Presentation::default();
    let now = Instant::now();
    for style in [BrushStyle::Solid, BrushStyle::Marker, BrushStyle::Textured] {
        config.write().pens_config.brush_config.style = style;
        let at = |i: u64| {
            let t = i as f64 * 0.05;
            Vector2::new(300.0 + 200.0 * t.cos(), 300.0 + 150.0 * (t * 1.3).sin())
        };
        engine.present(engine.camera.viewport(), &mut presentation);
        let before = presentation.images.len();
        for i in 0..1000 {
            pen(&mut engine, at(i), true, now);
        }
        engine.present(engine.camera.viewport(), &mut presentation);
        let count = presentation.images.len() - before;
        assert!(count < 80, "{style:?}: {count} images");

        // The ink still covers the whole path.
        for i in (0..998).step_by(7) {
            let p = at(i);
            let covered = presentation.images[before..].iter().any(|image| {
                let [tl, _, br, _] = image.quad;
                let size = br - tl;
                let x = ((p.x - tl.x) / size.x * image.width as f64) as i64;
                let y = ((p.y - tl.y) / size.y * image.height as f64) as i64;
                // textured strokes are dotted, so look at the neighbourhood too
                (-3..=3).any(|dx| {
                    (-3..=3).any(|dy| {
                        let (x, y) = (x + dx, y + dy);
                        x >= 0
                            && y >= 0
                            && x < image.width as i64
                            && y < image.height as i64
                            && image.data[((y * image.width as i64 + x) * 4 + 3) as usize] > 0
                    })
                })
            });
            assert!(covered, "{style:?}: no ink at point {i}");
        }
        pen(&mut engine, at(999), false, now);
        drain(&mut engine, &mut rx);
    }
}

fn strokes(engine: &Engine) -> (serde_json::Value, serde_json::Value) {
    let snapshot = engine.take_snapshot();
    (
        serde_json::to_value(&*snapshot.stroke_components).unwrap(),
        serde_json::to_value(&*snapshot.chrono_components).unwrap(),
    )
}

fn ids(presentation: &Presentation) -> Vec<ImageId> {
    presentation.images.iter().map(|i| i.id).collect()
}

fn pen(engine: &mut Engine, pos: Vector2, down: bool, now: Instant) {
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
    let _ = engine.handle_pen_event(event, None, now);
}

#[test]
fn file_tests_load_present_and_round_trip() {
    for name in FILES {
        let (mut engine, mut rx) = load(file(name));
        let presentation = settle(&mut engine, &mut rx);
        assert!(!presentation.images.is_empty(), "{name}: no images");

        let n_strokes = engine.take_snapshot().stroke_components.len();
        let groups: BTreeSet<u64> = presentation.images.iter().map(|i| i.group).collect();
        assert_eq!(groups.len(), n_strokes, "{name}: strokes without images");

        let bytes = block_on(engine.save_as_rnote_bytes(name.to_string()))
            .unwrap()
            .unwrap();
        let (reloaded, _rx) = load(bytes);
        assert_eq!(strokes(&engine), strokes(&reloaded), "{name}");
    }
}

#[test]
fn ids_are_stable_across_present_and_translation() {
    let (mut engine, mut rx) = load(file("v0-15-0-test.rnote"));
    let first = settle(&mut engine, &mut rx);
    assert_eq!(ids(&first), ids(&settle(&mut engine, &mut rx)));

    let _ = engine.select_with_bounds(engine.document.bounds(), SelectionCollision::Intersects);
    let _ = engine.change_pen_style(PenStyle::Selector);
    let _ = engine.select_all_strokes();
    let selected = settle(&mut engine, &mut rx);
    assert!(!selected.overlay.is_empty(), "no selection overlay");

    // Drag the selection, without lifting the pen.
    let content = engine.bounds_w_content_extended().unwrap();
    let start = selected
        .images
        .iter()
        .flat_map(|i| i.quad)
        .fold(content.maxs, |acc, p| acc.min(p))
        .lerp(
            selected
                .images
                .iter()
                .flat_map(|i| i.quad)
                .fold(content.mins, |acc, p| acc.max(p)),
            0.5,
        );
    let offset = Vector2::new(40.0, 30.0);
    let now = Instant::now();
    pen(&mut engine, start, true, now);
    pen(
        &mut engine,
        start + offset,
        true,
        now + Duration::from_millis(16),
    );

    let mut moved = Presentation::default();
    engine.present(engine.camera.viewport(), &mut moved);
    assert_eq!(ids(&selected), ids(&moved));
    for (a, b) in selected.images.iter().zip(&moved.images) {
        for (p, q) in a.quad.iter().zip(&b.quad) {
            assert!((*q - *p - offset).length() < 1e-6, "{p:?} -> {q:?}");
        }
    }
}

#[test]
fn live_ink_appends_images() {
    for style in [BrushStyle::Solid, BrushStyle::Marker, BrushStyle::Textured] {
        for builder in [
            PenPathBuilderType::Simple,
            PenPathBuilderType::Curved,
            PenPathBuilderType::Modeled,
        ] {
            let config = EngineConfigShared::from(EngineConfig::default());
            let mut engine = Engine::default();
            let _rx = engine.take_engine_tasks_rx().unwrap();
            let _ = engine.install_config(&config, None);
            config.write().pens_config.brush_config.style = style;
            config.write().pens_config.brush_config.builder_type = builder;

            let now = Instant::now();
            let mut previous: Vec<ImageDraw> = Vec::new();
            let mut presentation = Presentation::default();
            for i in 0..40 {
                let pos = Vector2::new(50.0 + 8.0 * i as f64, 100.0);
                pen(&mut engine, pos, true, now + Duration::from_millis(8 * i));
                engine.present(engine.camera.viewport(), &mut presentation);

                // Earlier images are kept, only the newest ones are added or merged.
                let kept = previous.len().saturating_sub(32);
                assert!(presentation.images.len() >= kept);
                for (a, b) in previous.iter().take(kept).zip(&presentation.images) {
                    assert_eq!(a.id, b.id, "{style:?} {builder:?}: redrawn");
                }
                // Only the unfinished tail is in the overlay.
                assert!(
                    presentation.overlay.len() <= 2,
                    "{style:?} {builder:?}: {} overlay items",
                    presentation.overlay.len()
                );
                if style == BrushStyle::Marker {
                    assert!(presentation.overlay.is_empty());
                    assert!(
                        presentation
                            .images
                            .iter()
                            .all(|i| i.blend == Blend::Multiply)
                    );
                }
                previous.clone_from(&presentation.images);
            }
            assert!(previous.len() > 1, "{style:?} {builder:?}");
        }
    }
}

#[test]
fn undo_restores_document_height() {
    let mut engine = Engine::default();
    let _rx = engine.take_engine_tasks_rx().unwrap();
    let _ = engine.set_doc_layout(Layout::FixedSize);
    let height = engine.document.height;
    let page = engine.document.config.format.height();

    let _ = engine.doc_add_page_fixed_size();
    assert_eq!(engine.document.height, height + page);
    let _ = engine.undo(Instant::now());
    assert_eq!(engine.document.height, height);
    let _ = engine.redo(Instant::now());
    assert_eq!(engine.document.height, height + page);

    let _ = engine.doc_remove_page_fixed_size();
    assert_eq!(engine.document.height, height);
    let _ = engine.undo(Instant::now());
    assert_eq!(engine.document.height, height + page);
}

#[test]
fn malformed_gzip_is_an_error() {
    let mut bytes = file("v0-15-0-test.rnote");
    let trailer = bytes.len() - 4;
    bytes[trailer..].copy_from_slice(&u32::MAX.to_le_bytes());
    assert!(block_on(EngineSnapshot::load_from_rnote_bytes(bytes)).is_err());
}

/// The colour a host shows at `p` for the images of one stroke, which composite over each other.
fn colour_at(presentation: &Presentation, p: Vector2) -> [f64; 4] {
    let mut out = [0.0; 4];
    for image in &presentation.images {
        let [tl, _, br, _] = image.quad;
        let size = br - tl;
        let x = ((p.x - tl.x) / size.x * image.width as f64).floor();
        let y = ((p.y - tl.y) / size.y * image.height as f64).floor();
        if x < 0.0 || y < 0.0 || x >= image.width as f64 || y >= image.height as f64 {
            continue;
        }
        let i = (y as usize * image.width as usize + x as usize) * 4;
        let a = image.data[i + 3] as f64 / 255.0;
        for (c, o) in out.iter_mut().enumerate() {
            *o = image.data[i + c] as f64 + *o * (1.0 - a);
        }
    }
    // without the opacity, which the live preview of translucent strokes doesn't have yet
    let a = (out[3] / 255.0).max(f64::EPSILON);
    [
        out[0] / a,
        out[1] / a,
        out[2] / a,
        (out[3] > 0.0) as u8 as f64,
    ]
}

fn assert_same_colours(a: &[[f64; 4]], b: &[[f64; 4]], what: &str) {
    for (i, (a, b)) in a.iter().zip(b).enumerate() {
        assert!(
            a.iter().zip(b).all(|(a, b)| (a - b).abs() <= 2.0),
            "{what}, sample {i}: {a:?} != {b:?}"
        );
    }
}

#[test]
fn merging_live_marker_images_keeps_the_colour() {
    for alpha in [1.0, 0.4] {
        let (mut engine, mut rx, config) = brush_engine();
        config.write().pens_config.brush_config.style = BrushStyle::Marker;
        config
            .write()
            .pens_config
            .brush_config
            .marker_options
            .stroke_color = Some(Color::new(1.0, 0.8, 0.0, alpha));
        let at = |i: u64| Vector2::new(30.0 + 20.0 * i as f64, 100.0);
        // Inside a single segment, and where two segments overlap.
        let middles = (0..30)
            .map(|i| at(i) + Vector2::new(10.0, 0.0))
            .collect::<Vec<_>>();
        let joints = (1..30).map(at).collect::<Vec<_>>();
        let sample = |engine: &Engine, points: &[Vector2]| {
            let mut presentation = Presentation::default();
            engine.present(engine.camera.viewport(), &mut presentation);
            let colours = points
                .iter()
                .map(|&p| colour_at(&presentation, p))
                .collect::<Vec<_>>();
            (presentation.images.len(), colours)
        };

        let now = Instant::now();
        for i in 0..32 {
            pen(&mut engine, at(i), true, now);
        }
        let (count_before, middles_before) = sample(&engine, &middles);
        let joints_before = sample(&engine, &joints).1;
        pen(&mut engine, at(32), true, now);
        let (count_after, middles_after) = sample(&engine, &middles);
        let joints_after = sample(&engine, &joints).1;
        assert!(count_after < count_before, "not merged");
        pen(&mut engine, at(32), false, now);
        drain(&mut engine, &mut rx);
        let middles_done = sample(&engine, &middles).1;
        let joints_done = sample(&engine, &joints).1;

        assert!(middles_done.iter().all(|c| c[3] == 1.0));
        assert_same_colours(&middles_before, &middles_after, "merge");
        assert_same_colours(&middles_before, &middles_done, "pen up");
        assert_same_colours(&joints_before, &joints_after, "merge at joints");
        assert_same_colours(&joints_after, &joints_done, "pen up at joints");
    }
}

#[test]
fn undoing_an_erase_keeps_the_content_inside_the_page() {
    for layout in [
        Layout::FixedSize,
        Layout::ContinuousVertical,
        Layout::SemiInfinite,
        Layout::Infinite,
    ] {
        for eraser in [
            EraserStyle::TrashCollidingStrokes,
            EraserStyle::SplitCollidingStrokes,
        ] {
            let (mut engine, _rx, config) = brush_engine();
            config.write().pens_config.eraser_config.style = eraser;
            let _ = engine.set_doc_layout(layout);
            let page = engine.document.config.format.height();
            let _ = engine.camera_set_size(Vector2::new(1000.0, page * 4.0));

            // A vertical line reaching into the third page.
            let shape = |y0: f64, y1: f64| {
                let mut stroke = BrushStroke::new(
                    Element::new(Vector2::new(50.0, y0), 0.5),
                    Default::default(),
                );
                stroke.extend_w_segments((1..=50).map(|i| Segment::LineTo {
                    end: Element::new(Vector2::new(50.0, y0 + (y1 - y0) * i as f64 / 50.0), 0.5),
                }));
                stroke.update_geometry();
                (Stroke::BrushStroke(stroke), None)
            };
            let _ = engine.import_generated_content(vec![shape(20.0, page * 2.5)], false);
            let tall = engine.document.height;

            let _ = engine.change_pen_style(PenStyle::Eraser);
            let now = Instant::now();
            let pos = Vector2::new(50.0, page * 0.5);
            pen(&mut engine, pos, true, now);
            pen(&mut engine, pos, false, now);
            // e.g. a settings change fits the document to what is left
            let _ = engine.doc_resize_to_fit_content();
            let _ = engine.undo(Instant::now());

            let bounds = engine.document.bounds();
            for stroke in engine.take_snapshot().stroke_components.values() {
                assert!(
                    bounds.contains(&stroke.bounds()),
                    "{layout:?} {eraser:?}: {:?} outside {bounds:?}, was {tall}",
                    stroke.bounds()
                );
            }
        }
    }
}

#[test]
fn split_erasing_shrinks_the_document() {
    let (mut engine, _rx, config) = brush_engine();
    config.write().pens_config.eraser_config.style = EraserStyle::SplitCollidingStrokes;
    let _ = engine.set_doc_layout(Layout::ContinuousVertical);
    let page = engine.document.config.format.height();
    let _ = engine.camera_set_size(Vector2::new(1000.0, page * 4.0));
    let now = Instant::now();
    for i in 0..=200 {
        pen(
            &mut engine,
            Vector2::new(50.0, 20.0 + 10.0 * i as f64),
            true,
            now,
        );
    }
    pen(&mut engine, Vector2::new(50.0, 2020.0), false, now);
    let tall = engine.document.height;

    let _ = engine.change_pen_style(PenStyle::Eraser);
    let _ = engine.camera_set_size(Vector2::new(1000.0, page * 4.0));
    for y in (100..=2030).step_by(10) {
        pen(&mut engine, Vector2::new(50.0, y as f64), true, now);
    }
    pen(&mut engine, Vector2::new(50.0, 2030.0), false, now);
    let _ = engine.doc_resize_autoexpand();
    assert!(
        engine.document.height < tall - 1500.0,
        "{tall} -> {}",
        engine.document.height
    );
}

/// The single highlight group of the overlay: its id and the area its paths cover.
fn highlight(engine: &Engine) -> (u64, parry2d_f64::bounding_volume::Aabb) {
    let mut presentation = Presentation::default();
    engine.present(engine.camera.viewport(), &mut presentation);
    let mut groups = presentation.overlay.iter().filter_map(|item| match item {
        DisplayItem::Group(group) => Some(group),
        _ => None,
    });
    let group = groups.next().expect("a highlight group");
    assert!(groups.next().is_none(), "one group only");

    let mut area = parry2d_f64::bounding_volume::Aabb::new_invalid();
    for item in group.flattened() {
        if let DisplayItem::Stroke { path, .. } | DisplayItem::Fill { path, .. } = item {
            let rect = kurbo::Shape::bounding_box(&path);
            area.take_point(Vector2::new(rect.x0, rect.y0));
            area.take_point(Vector2::new(rect.x1, rect.y1));
        }
    }
    (group.id, area)
}

#[test]
fn the_highlight_moves_with_the_selection_without_being_recorded_again() {
    let (mut engine, _rx, _config) = brush_engine();
    let now = Instant::now();
    for k in 0..100 {
        let origin = Vector2::new(100.0, 100.0 + 3.0 * k as f64);
        pen(&mut engine, origin, true, now);
        pen(&mut engine, origin + Vector2::new(100.0, 2.0), true, now);
        pen(&mut engine, origin + Vector2::new(200.0, 0.0), false, now);
    }
    let _ = engine.change_pen_style(PenStyle::Selector);
    let _ = engine.select_all_strokes();
    let (id, area) = highlight(&engine);

    let close = |a: Vector2, b: Vector2| (a - b).length() < 1.0;
    let drag = |engine: &mut Engine, from: Vector2, by: Vector2| {
        pen(engine, from, true, now);
        pen(engine, from + by, true, now);
    };

    let offset = Vector2::new(40.0, 30.0);
    drag(&mut engine, area.center(), offset);
    let (moving_id, moved) = highlight(&engine);
    assert_eq!(moving_id, id);
    assert!(close(moved.mins, area.mins + offset), "{moved:?}");
    pen(&mut engine, area.center() + offset, false, now);
    assert_eq!(highlight(&engine).0, id, "translated: nothing to record");

    // resize at the bottom right corner
    let (_, area) = highlight(&engine);
    let corner = engine
        .take_snapshot()
        .stroke_components
        .values()
        .fold(
            parry2d_f64::bounding_volume::Aabb::new_invalid(),
            |acc, s| acc.merged(&s.bounds()),
        )
        .maxs
        + Vector2::splat(9.0);
    drag(&mut engine, corner, Vector2::new(100.0, 100.0));
    let (resizing_id, resized) = highlight(&engine);
    assert_eq!(resizing_id, id);
    assert!(resized.extents().x > area.extents().x + 20.0, "{resized:?}");
    pen(&mut engine, corner + Vector2::new(100.0, 100.0), false, now);
    assert_ne!(highlight(&engine).0, id, "resized: widths changed");

    let id = highlight(&engine).0;
    let _ = engine.undo(now);
    let _ = engine.select_all_strokes();
    assert_ne!(highlight(&engine).0, id, "undo changed the strokes");
}
