//! Documents with extreme numbers must not crash the engine.
//!
//! `MUTATIONS` and `SEED` run more or other cases. `ONLY=/data/engine_snapshot/document` instead
//! tries every value on every number below that path, one at a time.

use futures::FutureExt;
use futures::executor::block_on;
use parry2d_f64::math::Vector2;
use rnote_compose::penpath::{Element, Segment};
use rnote_compose::shapes::{
    Arrow, CubicBezier, Ellipse, Line, Polygon, Polyline, QuadraticBezier, Rectangle, Shape,
};
use rnote_compose::style::rough::RoughOptions;
use rnote_compose::style::smooth::SmoothOptions;
use rnote_compose::style::textured::TexturedOptions;
use rnote_compose::{PenEvent, Style, Transformable};
use rnote_engine::Engine;
use rnote_engine::document::Layout;
use rnote_engine::engine::export::{
    DocExportFormat, DocExportPrefs, DocPagesExportFormat, DocPagesExportPrefs,
};
use rnote_engine::engine::{EngineSnapshot, EngineTaskReceiver, Presentation};
use rnote_engine::pens::PenStyle;
use rnote_engine::strokes::resize::ImageSizeOption;
use rnote_engine::strokes::textstroke::{RangedTextAttribute, TextAttribute};
use rnote_engine::strokes::{
    BitmapImage, BrushStroke, Content, ShapeStroke, Stroke, TextStroke, VectorImage,
};
use serde_json::Value;
use std::collections::HashSet;
use std::io::{Read, Write};
use std::time::{Duration, Instant};

fn v(x: f64, y: f64) -> Vector2 {
    Vector2::new(x, y)
}

fn el(x: f64, y: f64) -> Element {
    Element::new(v(x, y), 0.5)
}

fn ellipse() -> Ellipse {
    let mut ellipse = Ellipse {
        radii: v(40.0, 25.0),
        ..Default::default()
    };
    ellipse.translate(v(280.0, 50.0));
    ellipse
}

fn strokes() -> Vec<Stroke> {
    let shapes = [
        Shape::Line(Line {
            start: v(10.0, 10.0),
            end: v(120.0, 40.0),
        }),
        Shape::Arrow(Arrow::new(v(10.0, 60.0), v(120.0, 90.0))),
        Shape::Rectangle(Rectangle::from_corners(v(140.0, 10.0), v(220.0, 70.0))),
        Shape::Ellipse(ellipse()),
        Shape::QuadraticBezier(QuadraticBezier {
            start: v(10.0, 110.0),
            cp: v(60.0, 160.0),
            end: v(120.0, 110.0),
        }),
        Shape::CubicBezier(CubicBezier {
            start: v(140.0, 110.0),
            cp1: v(160.0, 160.0),
            cp2: v(200.0, 80.0),
            end: v(220.0, 120.0),
        }),
        Shape::Polyline(Polyline {
            start: v(240.0, 110.0),
            path: vec![v(280.0, 150.0), v(320.0, 110.0)],
        }),
        Shape::Polygon(Polygon {
            start: v(10.0, 180.0),
            path: vec![v(80.0, 180.0), v(40.0, 240.0)],
        }),
    ];
    let mut strokes = Vec::new();
    for shape in shapes {
        for style in [
            Style::Smooth(SmoothOptions::default()),
            Style::Rough(RoughOptions::default()),
        ] {
            strokes.push(Stroke::ShapeStroke(ShapeStroke::new(shape.clone(), style)));
        }
    }
    strokes.push(Stroke::ShapeStroke(ShapeStroke::new(
        Shape::Line(Line {
            start: v(100.0, 200.0),
            end: v(200.0, 230.0),
        }),
        Style::Textured(TexturedOptions::default()),
    )));
    for style in [
        Style::Smooth(SmoothOptions::default()),
        Style::Textured(TexturedOptions::default()),
        Style::Rough(RoughOptions::default()),
    ] {
        let mut brush = BrushStroke::new(el(20.0, 260.0), style);
        brush.extend_w_segments([
            Segment::LineTo {
                end: el(60.0, 280.0),
            },
            Segment::QuadBezTo {
                cp: v(80.0, 250.0),
                end: el(100.0, 270.0),
            },
            Segment::CubBezTo {
                cp1: v(120.0, 300.0),
                cp2: v(140.0, 250.0),
                end: el(160.0, 280.0),
            },
        ]);
        Content::update_geometry(&mut brush);
        strokes.push(Stroke::BrushStroke(brush));
    }
    let mut text = TextStroke::new(
        "two\nlines ä 🎉".to_owned(),
        v(20.0, 320.0),
        Default::default(),
    );
    text.text_style.set_max_width(Some(200.0));
    for attribute in [
        TextAttribute::FontSize(20.0),
        TextAttribute::FontWeight(700),
    ] {
        text.text_style
            .ranged_text_attributes
            .push(RangedTextAttribute {
                range: 0..3,
                attribute,
            });
    }
    strokes.push(Stroke::TextStroke(text));
    strokes.push(Stroke::VectorImage(
        VectorImage::from_svg_str(
            r#"<svg xmlns="http://www.w3.org/2000/svg" width="40" height="30"><rect width="30" height="20" fill="red"/></svg>"#,
            v(250.0, 200.0),
            ImageSizeOption::RespectOriginalSize,
        )
        .unwrap(),
    ));
    let mut png = Vec::new();
    cairo::ImageSurface::create(cairo::Format::ARgb32, 8, 6)
        .unwrap()
        .write_to_png(&mut png)
        .unwrap();
    strokes.push(Stroke::BitmapImage(
        BitmapImage::from_image_bytes(&png, v(320.0, 200.0), ImageSizeOption::RespectOriginalSize)
            .unwrap(),
    ));
    strokes
}

fn new_engine() -> (Engine, EngineTaskReceiver) {
    let mut engine = Engine::default();
    let rx = engine.take_engine_tasks_rx().unwrap();
    let _ = engine.camera_set_size(v(800.0, 600.0));
    (engine, rx)
}

fn save(engine: &Engine) -> Vec<u8> {
    block_on(engine.save_as_rnote_bytes(String::new()))
        .unwrap()
        .unwrap()
}

fn json(bytes: &[u8]) -> Value {
    let mut text = String::new();
    flate2::read::MultiGzDecoder::new(bytes)
        .read_to_string(&mut text)
        .unwrap();
    serde_json::from_str(&text).unwrap()
}

fn gzip(value: &Value) -> Vec<u8> {
    let mut encoder = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
    encoder
        .write_all(&serde_json::to_vec(value).unwrap())
        .unwrap();
    encoder.finish().unwrap()
}

fn base_document() -> Value {
    let (mut engine, _rx) = new_engine();
    let content = strokes().into_iter().map(|s| (s, None)).collect();
    let _ = engine.import_generated_content(content, false);
    // a few pages, not the hundred around the origin of an infinite layout
    let _ = engine.set_doc_layout(Layout::ContinuousVertical);
    json(&save(&engine))
}

/// The paths of all numbers, as JSON pointers.
fn numbers(value: &Value, path: String, out: &mut Vec<String>) {
    match value {
        Value::Number(_) => out.push(path),
        Value::Array(items) => items
            .iter()
            .enumerate()
            .for_each(|(i, item)| numbers(item, format!("{path}/{i}"), out)),
        Value::Object(map) => map
            .iter()
            .for_each(|(k, item)| numbers(item, format!("{path}/{k}"), out)),
        _ => {}
    }
}

struct Random(u64);

impl Random {
    fn next(&mut self, below: usize) -> usize {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        (self.0 % below as u64) as usize
    }
}

const SPECIALS: usize = 16;

fn special(index: usize, old: &Value) -> Value {
    let old = old.as_f64().unwrap_or(1.0);
    let floats = [
        0.0,
        -0.0,
        1e-300,
        1e-9,
        1e9,
        1e30,
        -1e30,
        1e300,
        -1e308,
        -old,
        old * 1e6,
    ];
    let integers: [i64; 5] = [0, 1, -1, 100_000, i64::from(u32::MAX)];
    match index {
        i if i < floats.len() => serde_json::json!(floats[i]),
        i => serde_json::json!(integers[i - floats.len()]),
    }
}

fn run_tasks(engine: &mut Engine, rx: &mut EngineTaskReceiver) {
    let mut presentation = Presentation::default();
    let start = Instant::now();
    loop {
        while let Some(Some(task)) = rx.recv().now_or_never() {
            let _ = engine.handle_engine_task(task);
        }
        engine.present(engine.camera.viewport(), &mut presentation);
        if presentation.placeholders.is_empty() || start.elapsed() > Duration::from_millis(500) {
            break;
        }
        std::thread::sleep(Duration::from_millis(2));
    }
}

fn pen(engine: &mut Engine, x: f64, y: f64, down: bool) {
    let element = el(x, y);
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
    let _ = engine.handle_pen_event(event, None, Instant::now());
}

fn export(engine: &Engine) {
    // exporting thousands of pages takes minutes, and is the same code
    let extents = engine.document.bounds().extents();
    if extents.x.max(extents.y) > 20_000.0 {
        return;
    }
    for export_format in [
        DocExportFormat::Svg,
        DocExportFormat::Pdf,
        DocExportFormat::Xopp,
    ] {
        let prefs = DocExportPrefs {
            export_format,
            ..Default::default()
        };
        let _ = block_on(engine.export_doc(String::new(), Some(prefs)));
    }
    let prefs = DocPagesExportPrefs {
        export_format: DocPagesExportFormat::Png,
        ..Default::default()
    };
    let _ = block_on(engine.export_doc_pages(Some(prefs)));
    let _ = block_on(engine.export_selection(None));
}

/// Open, show, export and save, then select, drag, export and save.
fn use_document(document: &Value) {
    let Ok(snapshot) = block_on(EngineSnapshot::load_from_rnote_bytes(gzip(document))) else {
        return;
    };
    // What the file said, as far as it was understood.
    let loaded = snapshot.stroke_components.clone();
    let (mut engine, mut rx) = new_engine();
    let _ = engine.load_snapshot(snapshot);
    run_tasks(&mut engine, &mut rx);
    export(&engine);

    let saved = block_on(EngineSnapshot::load_from_rnote_bytes(save(&engine)))
        .expect("the saved document opens again");
    // as values, where -0.0 equals 0.0
    let values = |strokes: &slotmap::SlotMap<_, std::sync::Arc<Stroke>>| {
        strokes
            .values()
            .map(|s| serde_json::to_value(&**s).unwrap())
            .collect::<Vec<_>>()
    };
    assert_eq!(
        values(&saved.stroke_components),
        values(&loaded),
        "untouched"
    );

    let _ = engine.change_pen_style(PenStyle::Selector);
    let _ = engine.select_all_strokes();
    run_tasks(&mut engine, &mut rx);
    for (x, y) in [(100.0, 100.0), (130.0, 120.0), (160.0, 90.0)] {
        pen(&mut engine, x, y, true);
    }
    pen(&mut engine, 160.0, 90.0, false);
    run_tasks(&mut engine, &mut rx);
    export(&engine);
    block_on(EngineSnapshot::load_from_rnote_bytes(save(&engine)))
        .expect("the edited document opens again");
}

/// Cases the random ones found, which the few of them that run by default may miss.
#[test]
fn found_numbers_do_not_crash() {
    let base = base_document();
    let strokes = base["data"]["engine_snapshot"]["stroke_components"]
        .as_array()
        .unwrap();
    // the path of the first stroke which has the given one below it
    let stroke = |below: &str| {
        let i = strokes
            .iter()
            .position(|s| s["value"].pointer(below).is_some())
            .unwrap();
        format!("/data/engine_snapshot/stroke_components/{i}/value{below}")
    };
    let cases = [
        // a panic in a render thread
        (
            stroke("/shapestroke/style/smooth/stroke_width"),
            Value::from(-30.0),
        ),
        // saved as null
        (
            stroke("/shapestroke/shape/ellipse/affine/3"),
            Value::from(-1e308),
        ),
        // gigabytes of dots, and minutes
        (
            stroke("/shapestroke/style/textured/density"),
            Value::from(100_000),
        ),
        // an overflow at the next stroke which is moved to the top
        (
            "/data/engine_snapshot/chrono_counter".to_owned(),
            Value::from(u32::MAX),
        ),
        // a stroke without its place in the order of drawing
        (
            "/data/engine_snapshot/chrono_components/14/version".to_owned(),
            Value::from(u32::MAX),
        ),
    ];
    for (path, value) in cases {
        let mut document = base.clone();
        *document
            .pointer_mut(&path)
            .unwrap_or_else(|| panic!("{path}")) = value;
        eprintln!("{path}");
        use_document(&document);
    }
}

#[test]
fn mutated_numbers_do_not_crash() {
    let env = |name: &str, default: u64| {
        std::env::var(name)
            .ok()
            .and_then(|s| s.parse().ok())
            .unwrap_or(default)
    };
    let base = base_document();
    let mut paths = Vec::new();
    numbers(
        &base["data"]["engine_snapshot"],
        "/data/engine_snapshot".to_owned(),
        &mut paths,
    );
    use_document(&base);

    let seed = env("SEED", 1);
    let mut cases: Vec<(u64, Vec<(String, usize)>)> = (seed..seed + env("MUTATIONS", 40))
        .map(|case| {
            let mut random = Random(case.wrapping_mul(0x9e3779b97f4a7c15) | 1);
            let mutations = (0..1 + random.next(3))
                .map(|_| {
                    (
                        paths[random.next(paths.len())].clone(),
                        random.next(SPECIALS),
                    )
                })
                .collect();
            (case, mutations)
        })
        .collect();
    if let Ok(prefix) = std::env::var("ONLY") {
        cases = paths
            .iter()
            .filter(|path| path.starts_with(&prefix))
            .flat_map(|path| (0..SPECIALS).map(|index| vec![(path.clone(), index)]))
            .zip(0..)
            .map(|(mutations, case)| (case, mutations))
            .collect();
        assert!(!cases.is_empty());
    }

    let mut failures = Vec::new();
    for (case, changes) in cases {
        let mut document = base.clone();
        let mut mutations = Vec::new();
        for (path, index) in changes {
            let slot = document.pointer_mut(&path).unwrap();
            *slot = special(index, slot);
            mutations.push(format!("{path}={slot}"));
        }
        // shown if the process aborts
        eprintln!("case {case}: {mutations:?}");
        let start = Instant::now();
        if let Err(panic) = std::panic::catch_unwind(|| use_document(&document)) {
            let message = panic
                .downcast_ref::<String>()
                .cloned()
                .or_else(|| panic.downcast_ref::<&str>().map(|s| (*s).to_owned()))
                .unwrap_or_default();
            let message: String = message.chars().take(150).collect();
            failures.push(format!("case {case}: {mutations:?} -> {message}"));
        }
        eprintln!("took {} {:.1}", case, start.elapsed().as_secs_f64());
    }
    assert!(failures.is_empty(), "{}", failures.join("\n"));
}
