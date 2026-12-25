//! A scripted editing session must save the same document as it did before the engine was optimized.

use futures::executor::block_on;
use parry2d_f64::bounding_volume::{Aabb, BoundingVolume};
use parry2d_f64::math::Vector2;
use rnote_compose::builders::PenPathBuilderType;
use rnote_compose::penpath::Element;
use rnote_compose::shapes::Shapeable;
use rnote_compose::{Color, PenEvent};
use rnote_engine::Engine;
use rnote_engine::document::Layout;
use rnote_engine::engine::{EngineConfig, EngineConfigShared, EngineSnapshot};
use rnote_engine::pens::PenStyle;
use rnote_engine::pens::pensconfig::eraserconfig::EraserStyle;
use rnote_engine::strokes::resize::ImageSizeOption;
use std::collections::HashSet;
use std::time::{Duration, Instant};

fn pen(engine: &mut Engine, pos: Vector2, down: bool, time: &mut Instant) {
    *time += Duration::from_millis(8);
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
    let _ = engine.handle_pen_event(event, None, *time);
}

fn drag(engine: &mut Engine, from: Vector2, step: Vector2, time: &mut Instant) {
    let mut pos = from;
    pen(engine, pos, true, time);
    for _ in 0..7 {
        pos += step;
        pen(engine, pos, true, time);
    }
    pen(engine, pos, false, time);
}

fn content(engine: &Engine) -> Aabb {
    engine
        .take_snapshot()
        .stroke_components
        .values()
        .fold(Aabb::new_invalid(), |acc, s| acc.merged(&s.bounds()))
}

/// A hash of the strokes and their order as they are saved.
fn saved(engine: &Engine) -> u64 {
    let snapshot = engine.take_snapshot();
    let json = serde_json::to_vec(&(
        &*snapshot.stroke_components,
        &*snapshot.chrono_components,
        snapshot.chrono_counter,
        snapshot.document.x,
        snapshot.document.y,
        snapshot.document.width,
        snapshot.document.height,
    ))
    .unwrap();
    json.iter().fold(0xcbf29ce484222325, |hash, &byte| {
        (hash ^ byte as u64).wrapping_mul(0x100000001b3)
    })
}

#[test]
fn scripted_edits_save_the_same_document() {
    let config = EngineConfigShared::from(EngineConfig::default());
    let mut engine = Engine::default();
    let _rx = engine.take_engine_tasks_rx().unwrap();
    let _ = engine.install_config(&config, None);
    config.write().pens_config.brush_config.builder_type = PenPathBuilderType::Simple;
    let _ = engine.camera_set_size(Vector2::new(2000.0, 2000.0));
    let time = &mut Instant::now();
    let mut hashes = Vec::new();

    // 400 strokes, enough to take the paths for large selections
    let _ = engine.change_pen_style(PenStyle::Brush);
    for k in 0..400 {
        let origin = Vector2::new(20.0 + (k % 20) as f64 * 40.0, 20.0 + (k / 20) as f64 * 30.0);
        pen(&mut engine, origin, true, time);
        for i in 1..8 {
            let offset = Vector2::new(3.0 * i as f64, 7.0 * (i as f64 * 1.3).sin());
            pen(&mut engine, origin + offset, true, time);
        }
        pen(&mut engine, origin + Vector2::new(24.0, 0.0), false, time);
    }
    hashes.push(saved(&engine));

    let _ = engine.select_all_strokes();
    drag(
        &mut engine,
        Vector2::new(300.0, 300.0),
        Vector2::new(13.25, 7.5),
        time,
    );
    hashes.push(saved(&engine));
    let bounds = content(&engine);
    drag(
        &mut engine,
        bounds.mins - Vector2::splat(9.0),
        Vector2::new(-9.0, -5.0),
        time,
    );
    hashes.push(saved(&engine));
    let bounds = content(&engine);
    drag(
        &mut engine,
        Vector2::new(bounds.maxs.x + 9.0, bounds.center().y),
        Vector2::new(-3.0, 11.0),
        time,
    );
    hashes.push(saved(&engine));

    let _ = engine.change_selection_stroke_colors(Color::new(1.0, 0.0, 0.0, 1.0));
    let _ = engine.change_selection_fill_colors(Color::new(0.0, 1.0, 0.0, 1.0));
    let _ = engine.invert_selection_colors();
    let _ = engine.duplicate_selection();
    hashes.push(saved(&engine));
    let _ = engine.trash_selection();
    hashes.push(saved(&engine));
    let _ = engine.undo(Instant::now());
    hashes.push(saved(&engine));
    let _ = engine.redo(Instant::now());
    hashes.push(saved(&engine));
    let _ = engine.undo(Instant::now());
    let _ = engine.undo(Instant::now());
    let _ = engine.undo(Instant::now());
    hashes.push(saved(&engine));
    let _ = engine.redo(Instant::now());
    let _ = engine.select_all_strokes();
    let content_copy = engine
        .extract_selection_content()
        .expect("selection content");
    let _ = engine.deselect_all_strokes();
    let _ = engine.insert_stroke_content(
        content_copy,
        Vector2::new(111.0, 222.0),
        ImageSizeOption::RespectOriginalSize,
    );
    hashes.push(saved(&engine));

    let _ = engine.deselect_all_strokes();
    for (style, shift) in [
        (EraserStyle::TrashCollidingStrokes, 0.0),
        (EraserStyle::SplitCollidingStrokes, 260.0),
    ] {
        config.write().pens_config.eraser_config.style = style;
        let _ = engine.change_pen_style(PenStyle::Eraser);
        let bounds = content(&engine);
        for i in 0..40 {
            let pos =
                bounds.mins + Vector2::new(shift + 30.0 + 17.0 * i as f64, 30.0 + 11.0 * i as f64);
            pen(&mut engine, pos, true, time);
        }
        pen(&mut engine, bounds.mins, false, time);
        hashes.push(saved(&engine));
    }
    let _ = engine.set_doc_layout(Layout::Infinite);
    let _ = engine.undo(Instant::now());
    hashes.push(saved(&engine));

    assert_eq!(hashes, EXPECTED, "{hashes:#018x?}");
}

/// Recorded with the engine as it was before the optimizations.
const EXPECTED: [u64; 13] = [
    0x52ba8dd2b2604899,
    0xd9652c87f94a6a27,
    0x34faf1afe3fcbe29,
    0xcce7610aabd3da77,
    0x118605a52f51190d,
    0xedb3cf1fe5f0a904,
    0x118605a52f51190d,
    0xedb3cf1fe5f0a904,
    0xf79d705ee9a0236d,
    0xfed4829709bd99ef,
    0x6426cc2aeb988398,
    0xd579f0a4a75ddf0f,
    0x6426cc2aeb988398,
];

#[test]
fn erasing_nothing_after_undo_keeps_redo() {
    let config = EngineConfigShared::from(EngineConfig::default());
    let mut engine = Engine::default();
    let _rx = engine.take_engine_tasks_rx().unwrap();
    let _ = engine.install_config(&config, None);
    let _ = engine.camera_set_size(Vector2::new(2000.0, 2000.0));
    let time = &mut Instant::now();

    let _ = engine.change_pen_style(PenStyle::Brush);
    for y in [100.0, 200.0] {
        drag(
            &mut engine,
            Vector2::new(100.0, y),
            Vector2::new(8.0, 0.0),
            time,
        );
    }
    let both = saved(&engine);
    let _ = engine.undo(Instant::now());

    let _ = engine.change_pen_style(PenStyle::Eraser);
    drag(
        &mut engine,
        Vector2::new(900.0, 900.0),
        Vector2::new(8.0, 0.0),
        time,
    );
    let _ = engine.redo(Instant::now());
    assert_eq!(saved(&engine), both);
}

#[test]
fn during_a_drag_the_document_is_current() {
    let config = EngineConfigShared::from(EngineConfig::default());
    let mut engine = Engine::default();
    let _rx = engine.take_engine_tasks_rx().unwrap();
    let _ = engine.install_config(&config, None);
    let _ = engine.camera_set_size(Vector2::new(1200.0, 900.0));
    let time = &mut Instant::now();

    let _ = engine.change_pen_style(PenStyle::Brush);
    for k in 0..200 {
        let origin = Vector2::new(
            100.0 + (k % 10) as f64 * 40.0,
            100.0 + (k / 10) as f64 * 20.0,
        );
        drag(&mut engine, origin, Vector2::new(3.0, 1.0), time);
    }
    let _ = engine.select_all_strokes();
    let before = content(&engine);

    pen(&mut engine, before.center(), true, time);
    let mut pos = before.center();
    for _ in 0..300 {
        pos += Vector2::new(1.3, 0.7);
        pen(&mut engine, pos, true, time);
    }
    let close = |a: Aabb, b: Aabb| (a.mins - b.mins).length() + (a.maxs - b.maxs).length() < 1e-6;
    let moved = before.translated(Vector2::new(1.3, 0.7) * 300.0);
    assert!(close(content(&engine), moved), "snapshot");

    let bytes = block_on(engine.save_as_rnote_bytes("drag.rnote".to_string()))
        .unwrap()
        .unwrap();
    let mut loaded = Engine::default();
    let _rx = loaded.take_engine_tasks_rx().unwrap();
    let _ = loaded.load_snapshot(block_on(EngineSnapshot::load_from_rnote_bytes(bytes)).unwrap());
    // the file keeps three decimals
    assert!((content(&loaded).mins - moved.mins).length() < 0.01, "file");

    let exported = engine
        .extract_document_content()
        .strokes
        .iter()
        .fold(Aabb::new_invalid(), |acc, s| acc.merged(&s.stroke.bounds()));
    assert!(close(exported, moved), "export");
    assert!(
        engine.extract_document_content().bounds.unwrap().maxs.x >= moved.maxs.x,
        "export bounds"
    );

    let _ = engine.handle_pen_event(PenEvent::Cancel, None, *time);
    assert!(close(content(&engine), moved), "cancel");
    let _ = engine.undo(Instant::now());
    let _ = engine.redo(Instant::now());
    assert!(close(content(&engine), moved), "redo");
}
