//! What is made through the interface can always be drawn, and what cannot be drawn is not
//! touched.

use futures::executor::block_on;
use parry2d_f64::math::Vector2;
use rnote_compose::builders::ShapeBuilderType;
use rnote_compose::penevent::{KeyboardKey, ModifierKey};
use rnote_compose::penpath::Element;
use rnote_compose::{Color, PenEvent};
use rnote_engine::Engine;
use rnote_engine::engine::{EngineConfig, EngineConfigShared, EngineSnapshot};
use rnote_engine::pens::PenStyle;
use rnote_engine::pens::pensconfig::brushconfig::BrushStyle;
use rnote_engine::pens::pensconfig::eraserconfig::EraserStyle;
use rnote_engine::pens::pensconfig::selectorconfig::SelectorStyle;
use rnote_engine::pens::pensconfig::shaperconfig::ShaperStyle;
use rnote_engine::pens::pensconfig::toolsconfig::ToolStyle;
use rnote_engine::strokes::Stroke;
use rnote_engine::strokes::resize::ImageSizeOption;
use rnote_engine::strokes::textstroke::TextAttribute;
use std::collections::HashSet;
use std::time::{Duration, Instant};

struct Host {
    engine: Engine,
    config: EngineConfigShared,
    time: Instant,
}

impl Host {
    fn new() -> Self {
        let config = EngineConfigShared::from(EngineConfig::default());
        let mut engine = Engine::default();
        let rx = engine.take_engine_tasks_rx().unwrap();
        std::mem::forget(rx);
        let _ = engine.install_config(&config, None);
        let _ = engine.camera_set_size(Vector2::new(800.0, 600.0));
        Self {
            engine,
            config,
            time: Instant::now(),
        }
    }

    fn style(&mut self, style: PenStyle) {
        let _ = self.engine.change_pen_style(style);
    }

    fn event(&mut self, event: PenEvent) {
        self.time += Duration::from_millis(8);
        let _ = self.engine.handle_pen_event(event, None, self.time);
    }

    fn down(&mut self, pos: Vector2, pressure: f64) {
        self.event(PenEvent::Down {
            element: Element::new(pos, pressure),
            modifier_keys: HashSet::new(),
        });
    }

    fn up(&mut self, pos: Vector2) {
        self.event(PenEvent::Up {
            element: Element::new(pos, 0.5),
            modifier_keys: HashSet::new(),
        });
    }

    fn drag(&mut self, points: &[Vector2]) {
        for &p in points {
            self.down(p, 0.7);
        }
        self.up(*points.last().unwrap());
    }

    fn key(&mut self, keyboard_key: KeyboardKey, modifiers: &[ModifierKey]) {
        self.event(PenEvent::KeyPressed {
            keyboard_key,
            modifier_keys: modifiers.iter().copied().collect(),
        });
    }

    fn text(&mut self, text: &str) {
        self.event(PenEvent::Text {
            text: text.to_string(),
        });
    }

    fn strokes(&self) -> Vec<Stroke> {
        self.engine
            .take_snapshot()
            .stroke_components
            .values()
            .map(|s| (**s).clone())
            .collect()
    }

    fn assert_drawable(&self, what: &str) {
        for stroke in self.strokes() {
            assert!(stroke.is_drawable(), "{what}: {stroke:?}");
        }
    }
}

struct Random(u64);

impl Random {
    fn below(&mut self, n: usize) -> usize {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        (self.0 % n as u64) as usize
    }

    fn pos(&mut self) -> Vector2 {
        Vector2::new(self.below(500) as f64, self.below(400) as f64)
    }
}

#[test]
fn replacing_formatted_text_keeps_the_box() {
    let mut host = Host::new();
    host.style(PenStyle::Typewriter);
    host.down(Vector2::new(100.0, 100.0), 0.5);
    host.up(Vector2::new(100.0, 100.0));
    host.text("abcdef");
    host.key(KeyboardKey::Home, &[]);
    host.key(KeyboardKey::NavRight, &[]);
    host.key(KeyboardKey::NavRight, &[ModifierKey::KeyboardShift]);
    let _ = host
        .engine
        .text_selection_toggle_attribute(TextAttribute::FontWeight(700));
    host.key(KeyboardKey::Unicode('a'), &[ModifierKey::KeyboardCtrl]);
    host.text("x");

    let strokes = host.strokes();
    let [Stroke::TextStroke(text)] = strokes.as_slice() else {
        panic!("{strokes:?}");
    };
    assert_eq!(text.text, "x");
    assert!(text.text_style.ranged_text_attributes.is_empty());
    host.assert_drawable("replaced");
}

#[test]
fn attributes_follow_the_text() {
    use rnote_engine::strokes::textstroke::{RangedTextAttribute, TextStroke, TextStyle};
    use unicode_segmentation::GraphemeCursor;

    let bold = |range: std::ops::Range<usize>| {
        let mut style = TextStyle::default();
        style.ranged_text_attributes = vec![RangedTextAttribute {
            attribute: TextAttribute::FontWeight(700),
            range,
        }];
        TextStroke::new("abcdef".to_string(), Vector2::ZERO, style)
    };
    let ranges = |t: &TextStroke| {
        t.text_style
            .ranged_text_attributes
            .iter()
            .map(|a| (a.range.start, a.range.end))
            .collect::<Vec<_>>()
    };
    let replace = |from: usize, to: usize, with: &str| {
        let mut text = bold(2..4);
        let mut a = GraphemeCursor::new(from, text.text.len(), true);
        let mut b = GraphemeCursor::new(to, text.text.len(), true);
        text.replace_text_between_selection_cursors(&mut a, &mut b, with);
        ranges(&text)
    };

    // around, inside, over the start, over the end, exactly, at the borders
    assert_eq!(replace(0, 6, "x"), []);
    assert_eq!(replace(2, 3, "xyz"), [(2, 6)]);
    assert_eq!(replace(1, 3, "x"), [(2, 3)]);
    assert_eq!(replace(3, 5, "x"), [(2, 3)]);
    assert_eq!(replace(2, 4, "x"), [(2, 3)]);
    assert_eq!(replace(0, 2, ""), [(0, 2)]);
    assert_eq!(replace(4, 6, ""), [(2, 4)]);
    assert_eq!(replace(2, 2, "x"), [(2, 5)]);
    assert_eq!(replace(4, 4, "x"), [(2, 4)]);
    assert_eq!(replace(0, 0, "x"), [(3, 5)]);
}

/// A file with one stroke of each kind which cannot be drawn, and a good one.
fn damaged() -> Host {
    let mut host = Host::new();
    host.drag(&[Vector2::new(300.0, 300.0), Vector2::new(400.0, 300.0)]);
    host.drag(&[Vector2::new(300.0, 350.0), Vector2::new(400.0, 350.0)]);
    let mut json = serde_json::to_value(host.engine.take_snapshot()).unwrap();
    let slot = json["stroke_components"]
        .as_array_mut()
        .unwrap()
        .iter_mut()
        .find(|slot| !slot["value"].is_null())
        .unwrap();
    slot["value"]["brushstroke"]["path"]["start"]["pos"] = serde_json::json!([1e300, 0.0]);
    let snapshot: EngineSnapshot = serde_json::from_value(json).unwrap();
    let _ = host.engine.load_snapshot(snapshot);
    host
}

#[test]
fn undrawable_strokes_are_not_touched() {
    let undrawable = |host: &Host| {
        host.strokes()
            .into_iter()
            .filter(|s| !s.is_drawable())
            .map(|s| serde_json::to_string(&s).unwrap())
            .collect::<Vec<_>>()
    };
    let mut host = damaged();
    let before = undrawable(&host);
    assert_eq!(before.len(), 1);

    let _ = host.engine.select_all_strokes();
    let _ = host.engine.change_selection_stroke_colors(Color::RED);
    let _ = host.engine.invert_selection_colors();
    let _ = host.engine.trash_selection();
    assert_eq!(undrawable(&host), before);
    assert_eq!(host.strokes().len(), 1, "the drawable stroke is deleted");

    // around the empty corner, with both erasers and a rectangle
    host.style(PenStyle::Eraser);
    for style in [
        EraserStyle::TrashCollidingStrokes,
        EraserStyle::SplitCollidingStrokes,
    ] {
        host.config.write().pens_config.eraser_config.style = style;
        host.drag(&[Vector2::new(-20.0, -20.0), Vector2::new(20.0, 20.0)]);
    }
    host.style(PenStyle::Selector);
    host.config.write().pens_config.selector_config.style = SelectorStyle::Rectangle;
    host.drag(&[Vector2::new(-50.0, -50.0), Vector2::new(50.0, 50.0)]);
    let _ = host.engine.trash_selection();
    assert_eq!(undrawable(&host), before);

    let _ = host.engine.doc_remove_page_fixed_size();
    assert_eq!(undrawable(&host), before);
    let _ = host.engine.clear();
    assert!(host.strokes().is_empty());
}

#[test]
fn a_bad_text_range_does_not_hide_the_text() {
    let mut host = Host::new();
    let _ = host
        .engine
        .insert_text("abc".to_string(), Some(Vector2::new(100.0, 100.0)));
    let mut json = serde_json::to_value(host.engine.take_snapshot()).unwrap();
    let slot = json["stroke_components"]
        .as_array_mut()
        .unwrap()
        .iter_mut()
        .find(|slot| !slot["value"].is_null())
        .unwrap();
    slot["value"]["textstroke"]["text_style"]["ranged_text_attributes"] = serde_json::json!([
        { "attribute": { "underline": true }, "range": { "start": 2, "end": 1 } },
        { "attribute": { "underline": true }, "range": { "start": 1, "end": 900 } },
        { "attribute": { "font_size": -1.0 }, "range": { "start": 0, "end": 3 } },
    ]);
    let snapshot: EngineSnapshot = serde_json::from_value(json).unwrap();
    let _ = host.engine.load_snapshot(snapshot);
    host.assert_drawable("bad ranges");
    let content = block_on(async { host.engine.export_doc("t".to_string(), None).await }).unwrap();
    assert!(!content.unwrap().is_empty());
}

#[test]
fn bad_camera_values_are_replaced() {
    for zoom in [0.0, -1.0, -1e308, 1e308] {
        let host = Host::new();
        let mut json = serde_json::to_value(host.engine.take_snapshot()).unwrap();
        json["camera"]["zoom"] = serde_json::json!(zoom);
        json["camera"]["offset"] = serde_json::json!([-1e308, 1e308]);
        json["camera"]["size"] = serde_json::json!([0.0, -5.0]);
        let snapshot: EngineSnapshot = serde_json::from_value(json).unwrap();
        let mut host = Host::new();
        let _ = host.engine.load_snapshot(snapshot);
        let zoom = host.engine.camera.total_zoom();
        assert!((0.2..=6.0).contains(&zoom), "{zoom}");
        host.drag(&[Vector2::new(10.0, 10.0), Vector2::new(50.0, 50.0)]);
        host.assert_drawable("bad camera");
    }
}

#[test]
fn numbers_saved_as_null_are_read() {
    let mut host = Host::new();
    host.drag(&[Vector2::new(300.0, 300.0), Vector2::new(400.0, 300.0)]);
    let snapshot = host.engine.take_snapshot();
    let mut json = serde_json::to_value(&snapshot).unwrap();
    let slot = json["stroke_components"]
        .as_array_mut()
        .unwrap()
        .iter_mut()
        .find(|slot| !slot["value"].is_null())
        .unwrap();
    slot["value"]["brushstroke"]["path"]["start"]["pressure"] = serde_json::Value::Null;
    json["camera"]["zoom"] = serde_json::Value::Null;
    let file = serde_json::json!({ "version": "0.15.0", "data": { "engine_snapshot": json } });
    let mut encoder = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
    std::io::Write::write_all(&mut encoder, file.to_string().as_bytes()).unwrap();
    let loaded = block_on(EngineSnapshot::load_from_rnote_bytes(
        encoder.finish().unwrap(),
    ))
    .unwrap();
    assert_eq!(loaded.repaired_numbers, 2);
    assert_eq!(loaded.stroke_components.len(), 1);
}

#[test]
fn shapes_dragged_in_every_direction_are_drawable() {
    let mut host = Host::new();
    host.style(PenStyle::Shaper);
    for builder in [ShapeBuilderType::Rectangle, ShapeBuilderType::Ellipse] {
        host.config.write().pens_config.shaper_config.builder_type = builder;
        let start = Vector2::new(300.0, 300.0);
        for (x, y) in [(-50.0, -40.0), (-50.0, 40.0), (50.0, -40.0), (50.0, 40.0)] {
            host.drag(&[start, start + Vector2::new(x, y)]);
        }
    }
    assert_eq!(host.strokes().len(), 8);
    host.assert_drawable("dragged");
    for stroke in host.strokes() {
        let bounds = rnote_compose::shapes::Shapeable::bounds(&stroke);
        assert!(bounds.mins.x < bounds.maxs.x && bounds.mins.y < bounds.maxs.y);
    }
}

#[test]
fn xopp_without_pressure_is_drawable() {
    let xml = br##"<?xml version="1.0" standalone="no"?>
<xournal creator="x" fileversion="4"><page width="595" height="842">
<background type="solid" color="#ffffffff" style="plain"/><layer>
<stroke tool="pen" color="#000000ff" width="1.4 0 0">10 10 20 20 30 30</stroke>
</layer></page></xournal>"##;
    let mut encoder = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
    std::io::Write::write_all(&mut encoder, xml).unwrap();
    let snapshot = block_on(EngineSnapshot::load_from_xopp_bytes(
        encoder.finish().unwrap(),
        Default::default(),
    ))
    .unwrap();
    let mut host = Host::new();
    let _ = host.engine.load_snapshot(snapshot);
    assert_eq!(host.strokes().len(), 1);
    host.assert_drawable("xopp");
}

#[test]
fn whatever_the_interface_makes_is_drawable() {
    const SHAPES: [ShapeBuilderType; 14] = [
        ShapeBuilderType::Line,
        ShapeBuilderType::Arrow,
        ShapeBuilderType::Rectangle,
        ShapeBuilderType::Grid,
        ShapeBuilderType::CoordSystem2D,
        ShapeBuilderType::CoordSystem3D,
        ShapeBuilderType::QuadrantCoordSystem2D,
        ShapeBuilderType::Ellipse,
        ShapeBuilderType::FociEllipse,
        ShapeBuilderType::QuadBez,
        ShapeBuilderType::CubBez,
        ShapeBuilderType::Polyline,
        ShapeBuilderType::Polygon,
        ShapeBuilderType::Line,
    ];
    const KEYS: [KeyboardKey; 9] = [
        KeyboardKey::Unicode('a'),
        KeyboardKey::BackSpace,
        KeyboardKey::Delete,
        KeyboardKey::CarriageReturn,
        KeyboardKey::NavLeft,
        KeyboardKey::NavRight,
        KeyboardKey::Home,
        KeyboardKey::End,
        KeyboardKey::Escape,
    ];
    let steps: usize = std::env::var("STEPS")
        .ok()
        .and_then(|s| s.parse().ok())
        .unwrap_or(1500);

    for seed in [1, 2, 3, 4] {
        let mut random = Random(0x9E37_79B9_7F4A_7C15 ^ seed);
        let mut host = Host::new();

        for step in 0..steps {
            // Positions repeat often enough for clicks without movement and degenerate shapes.
            let p = random.pos();
            let q = if random.below(5) == 0 {
                p
            } else {
                random.pos()
            };
            match random.below(20) {
                0 => {
                    let style = [
                        PenStyle::Brush,
                        PenStyle::Shaper,
                        PenStyle::Typewriter,
                        PenStyle::Eraser,
                        PenStyle::Selector,
                        PenStyle::Tools,
                    ][random.below(6)];
                    host.style(style);
                }
                1 => {
                    let mut config = host.config.write();
                    let pens = &mut config.pens_config;
                    pens.brush_config.style =
                        [BrushStyle::Marker, BrushStyle::Solid, BrushStyle::Textured]
                            [random.below(3)];
                    pens.shaper_config.style =
                        [ShaperStyle::Smooth, ShaperStyle::Rough][random.below(2)];
                    pens.shaper_config.builder_type = SHAPES[random.below(SHAPES.len())];
                    pens.eraser_config.style = [
                        EraserStyle::TrashCollidingStrokes,
                        EraserStyle::SplitCollidingStrokes,
                    ][random.below(2)];
                    pens.selector_config.style = [
                        SelectorStyle::Polygon,
                        SelectorStyle::Rectangle,
                        SelectorStyle::Single,
                        SelectorStyle::IntersectingPath,
                    ][random.below(4)];
                    pens.tools_config.style = [
                        ToolStyle::VerticalSpace,
                        ToolStyle::OffsetCamera,
                        ToolStyle::Zoom,
                        ToolStyle::Laser,
                    ][random.below(4)];
                }
                2..=8 => {
                    let pressure = random.below(11) as f64 / 10.0;
                    host.down(p, pressure);
                    if random.below(3) != 0 {
                        host.down(p.lerp(q, 0.5), pressure);
                        host.down(q, pressure);
                        host.up(q);
                    } else {
                        host.up(p);
                    }
                }
                9 => host.key(
                    KEYS[random.below(KEYS.len())],
                    [
                        &[][..],
                        &[ModifierKey::KeyboardShift],
                        &[ModifierKey::KeyboardCtrl],
                    ][random.below(3)],
                ),
                10 => host.text(["x", "é", "word and\nline", " "][random.below(4)]),
                11 => {
                    let attribute = match random.below(3) {
                        0 => TextAttribute::Underline(true),
                        1 => TextAttribute::FontSize(8.0 + random.below(40) as f64),
                        _ => TextAttribute::FontWeight(700),
                    };
                    let _ = host.engine.text_selection_toggle_attribute(attribute);
                }
                12 => {
                    let _ = host.engine.undo(Instant::now());
                }
                13 => {
                    let _ = host.engine.redo(Instant::now());
                }
                14 => {
                    let _ = match random.below(4) {
                        0 => host.engine.select_all_strokes(),
                        1 => host.engine.duplicate_selection(),
                        2 => host.engine.trash_selection(),
                        _ => host.engine.deselect_all_strokes(),
                    };
                }
                15 => {
                    let _ = match random.below(4) {
                        0 => host.engine.change_selection_stroke_colors(Color::RED),
                        1 => host.engine.change_selection_fill_colors(Color::GREEN),
                        2 => host.engine.invert_selection_colors(),
                        _ => host.engine.text_change_color(Color::BLUE),
                    };
                }
                16 => {
                    // paste
                    if let Some(content) = host.engine.extract_selection_content() {
                        let _ = host.engine.insert_stroke_content(
                            content,
                            q,
                            ImageSizeOption::RespectOriginalSize,
                        );
                    }
                }
                _ => host.drag(&[p, p.lerp(q, 0.3), q]),
            }
            if step % 50 == 49 {
                host.assert_drawable(&format!("seed {seed}, step {step}"));
                // Keeps a run of thousands of steps short.
                if host.strokes().len() > 150 {
                    let _ = host.engine.clear();
                }
            }
        }
        host.assert_drawable(&format!("seed {seed}"));
    }
}
