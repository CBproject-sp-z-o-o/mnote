//! The engine as a GPU host uses it: load, present, pen events, undo, save.

use futures::executor::block_on;
use parry2d_f64::math::Vector2;
use rnote_compose::PenEvent;
use rnote_compose::builders::PenPathBuilderType;
use rnote_compose::penpath::Element;
use rnote_engine::document::Layout;
use rnote_engine::engine::{
    Blend, EngineConfig, EngineConfigShared, EngineSnapshot, EngineTaskReceiver, ImageDraw,
    ImageId, Presentation,
};
use rnote_engine::pens::pensconfig::brushconfig::BrushStyle;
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
        let task = block_on(rx.recv()).unwrap();
        let _ = engine.handle_engine_task(task);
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
    let _ = engine.change_pen_style(rnote_engine::pens::PenStyle::Selector);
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

                // Earlier images are kept, only new ones are added.
                assert!(presentation.images.len() >= previous.len());
                for (a, b) in previous.iter().zip(&presentation.images) {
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
            assert!(previous.len() > 20, "{style:?} {builder:?}");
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
