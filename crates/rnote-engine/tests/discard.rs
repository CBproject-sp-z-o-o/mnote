//! Discarding pen input that was never meant as ink leaves the document as before pen down.

use futures::executor::block_on;
use parry2d_f64::math::Vector2;
use rnote_compose::builders::{PenPathBuilderType, ShapeBuilderType};
use rnote_compose::penpath::Element;
use rnote_compose::{PenEvent, penevent::KeyboardKey};
use rnote_engine::Engine;
use rnote_engine::engine::{EngineConfig, EngineConfigShared};
use rnote_engine::pens::PenStyle;
use rnote_engine::pens::pensconfig::eraserconfig::EraserStyle;
use rnote_engine::pens::pensconfig::selectorconfig::SelectorStyle;
use rnote_engine::pens::pensconfig::toolsconfig::ToolStyle;
use rnote_engine::strokes::resize::ImageSizeOption;
use std::collections::HashSet;
use std::time::{Duration, Instant};

struct Session {
    engine: Engine,
    config: EngineConfigShared,
    time: Instant,
}

impl Session {
    fn new() -> Self {
        let config = EngineConfigShared::from(EngineConfig::default());
        let mut engine = Engine::default();
        let rx = engine.take_engine_tasks_rx().unwrap();
        std::mem::forget(rx);
        let _ = engine.install_config(&config, None);
        config.write().pens_config.brush_config.builder_type = PenPathBuilderType::Simple;
        let _ = engine.camera_set_size(Vector2::new(800.0, 600.0));
        Self {
            engine,
            config,
            time: Instant::now(),
        }
    }

    /// Four strokes across the top of the document.
    fn with_strokes() -> Self {
        let mut s = Self::new();
        for y in [100.0, 150.0, 200.0, 250.0] {
            s.line(Vector2::new(100.0, y), Vector2::new(400.0, y));
        }
        s
    }

    fn element(&mut self, pos: Vector2) -> Element {
        self.time += Duration::from_millis(8);
        Element::new(pos, 0.5)
    }

    fn down(&mut self, pos: Vector2) {
        let element = self.element(pos);
        let _ = self.engine.handle_pen_event(
            PenEvent::Down {
                element,
                modifier_keys: HashSet::new(),
            },
            None,
            self.time,
        );
    }

    fn up(&mut self, pos: Vector2) {
        let element = self.element(pos);
        let _ = self.engine.handle_pen_event(
            PenEvent::Up {
                element,
                modifier_keys: HashSet::new(),
            },
            None,
            self.time,
        );
    }

    /// Pen down and moving, without pen up.
    fn press(&mut self, from: Vector2, to: Vector2) {
        for i in 0..8 {
            self.down(from + (to - from) * (i as f64 / 7.0));
        }
    }

    fn hover(&mut self, pos: Vector2) {
        let element = self.element(pos);
        let _ = self.engine.handle_pen_event(
            PenEvent::Proximity {
                element,
                modifier_keys: HashSet::new(),
            },
            None,
            self.time,
        );
    }

    fn line(&mut self, from: Vector2, to: Vector2) {
        self.press(from, to);
        self.up(to);
    }

    fn text(&mut self, text: &str) {
        let event = PenEvent::Text {
            text: text.to_owned(),
        };
        let _ = self.engine.handle_pen_event(event, None, self.time);
    }

    fn saved(&self) -> Vec<u8> {
        block_on(self.engine.save_as_rnote_bytes(String::new()))
            .unwrap()
            .unwrap()
    }

    fn discard(&mut self) {
        let flags = self.engine.discard_current_input();
        assert!(!flags.store_modified);
    }

    /// Discarding the input from `from` to `to` changes nothing, neither does undo history.
    fn assert_discarded(&mut self, from: Vector2, to: Vector2) {
        let before = self.saved();
        self.press(from, to);
        self.discard();
        assert_eq!(self.saved(), before);
        // and again, with nothing in progress
        self.discard();
        assert_eq!(self.saved(), before);
    }

    fn selected(&self) -> usize {
        self.engine
            .extract_selection_content()
            .map_or(0, |content| content.strokes.len())
    }

    fn select(&mut self, style: SelectorStyle) {
        self.config.write().pens_config.selector_config.style = style;
        let _ = self.engine.change_pen_style(PenStyle::Selector);
        // the two upper strokes
        self.line(Vector2::new(80.0, 80.0), Vector2::new(480.0, 190.0));
        assert_eq!(self.selected(), 2);
    }
}

#[test]
fn a_brush_stroke_in_progress() {
    let mut s = Session::with_strokes();
    s.assert_discarded(Vector2::new(100.0, 300.0), Vector2::new(400.0, 320.0));
    // far enough down to grow the document
    s.assert_discarded(Vector2::new(100.0, 500.0), Vector2::new(400.0, 1100.0));

    // redo stays, and the undo steps are the same as before
    let all = s.saved();
    let _ = s.engine.undo(Instant::now());
    let three = s.saved();
    s.assert_discarded(Vector2::new(100.0, 300.0), Vector2::new(400.0, 320.0));
    let _ = s.engine.redo(Instant::now());
    assert_eq!(s.saved(), all);
    let _ = s.engine.undo(Instant::now());
    assert_eq!(s.saved(), three);

    // the next stroke is an ordinary one
    s.line(Vector2::new(100.0, 300.0), Vector2::new(400.0, 320.0));
    assert_ne!(s.saved(), three);
    let _ = s.engine.undo(Instant::now());
    assert_eq!(s.saved(), three);
}

#[test]
fn a_stroke_interrupted_by_a_paste() {
    let mut s = Session::with_strokes();
    // copied elsewhere, as selecting here would change the order of the strokes
    let content = Session::with_strokes().engine.extract_document_content();
    let count = |s: &Session| s.engine.take_snapshot().stroke_components.len();

    s.press(Vector2::new(100.0, 300.0), Vector2::new(400.0, 320.0));
    assert_eq!(count(&s), 5);
    let _ = s.engine.insert_stroke_content(
        content,
        Vector2::new(100.0, 400.0),
        ImageSizeOption::RespectOriginalSize,
    );
    let flags = s.engine.discard_current_input();
    assert!(flags.store_modified);
    // the four strokes and their pasted copies, not the one that was being drawn
    assert_eq!(count(&s), 8);
    // the paste is the only step since the four strokes
    let _ = s.engine.undo(Instant::now());
    assert_eq!(count(&s), 4);
    let _ = s.engine.undo(Instant::now());
    assert_eq!(count(&s), 3);
    let _ = s.engine.redo(Instant::now());
    let _ = s.engine.redo(Instant::now());
    assert_eq!(count(&s), 8);
}

/// A pen seen hovering was lifted, even without pen up: that input cannot be discarded any more.
#[test]
fn hovering_ends_the_input() {
    for (pen, tool) in [
        (PenStyle::Brush, ToolStyle::Laser),
        (PenStyle::Eraser, ToolStyle::Laser),
        (PenStyle::Tools, ToolStyle::VerticalSpace),
    ] {
        let mut s = Session::with_strokes();
        s.config.write().pens_config.eraser_config.style = EraserStyle::SplitCollidingStrokes;
        s.config.write().pens_config.tools_config.style = tool;
        let _ = s.engine.change_pen_style(pen);
        let before = s.saved();
        s.press(Vector2::new(250.0, 100.0), Vector2::new(250.0, 275.0));
        s.hover(Vector2::new(600.0, 500.0));
        let ended = s.saved();
        assert_ne!(ended, before, "{pen:?}");
        s.discard();
        assert_eq!(s.saved(), ended, "{pen:?}");
        // it is an undo step of its own
        assert!(s.engine.can_undo());
        let _ = s.engine.undo(Instant::now());
        let _ = s.engine.redo(Instant::now());
        assert_eq!(s.saved(), ended, "{pen:?}");
        // and the next input is discarded as usual
        s.assert_discarded(Vector2::new(150.0, 80.0), Vector2::new(150.0, 280.0));
    }
}

#[test]
fn what_an_eraser_changed() {
    for style in [
        EraserStyle::TrashCollidingStrokes,
        EraserStyle::SplitCollidingStrokes,
    ] {
        let mut s = Session::with_strokes();
        s.config.write().pens_config.eraser_config.style = style;
        let _ = s.engine.change_pen_style(PenStyle::Eraser);
        // the steps of the pen hit the strokes
        let (from, to) = (Vector2::new(250.0, 75.0), Vector2::new(250.0, 250.0));
        let before = s.saved();
        s.press(from, to);
        assert_ne!(s.saved(), before);
        s.discard();
        assert_eq!(s.saved(), before);
        s.assert_discarded(from, to);
    }
}

#[test]
fn a_selection_drag_and_a_new_selection() {
    let mut s = Session::with_strokes();
    s.select(SelectorStyle::Rectangle);
    // drag the selection
    s.assert_discarded(Vector2::new(250.0, 100.0), Vector2::new(600.0, 700.0));
    assert_eq!(s.selected(), 2);
    // start another one elsewhere, which deselects
    s.assert_discarded(Vector2::new(500.0, 180.0), Vector2::new(80.0, 280.0));
    assert_eq!(s.selected(), 2);
    // dragging afterwards works
    let before = s.saved();
    s.line(Vector2::new(250.0, 100.0), Vector2::new(270.0, 110.0));
    assert_ne!(s.saved(), before);
}

#[test]
fn a_dragged_shape() {
    let mut s = Session::with_strokes();
    let _ = s.engine.change_pen_style(PenStyle::Shaper);
    s.config.write().pens_config.shaper_config.builder_type = ShapeBuilderType::Rectangle;
    s.assert_discarded(Vector2::new(100.0, 300.0), Vector2::new(400.0, 400.0));
    let before = s.saved();
    s.up(Vector2::new(400.0, 400.0));
    assert_eq!(s.saved(), before);
}

#[test]
fn a_polyline_keeps_its_earlier_points() {
    let points = [
        Vector2::new(100.0, 300.0),
        Vector2::new(200.0, 400.0),
        Vector2::new(300.0, 320.0),
    ];
    let draw = |discard: bool| {
        let mut s = Session::new();
        let _ = s.engine.change_pen_style(PenStyle::Shaper);
        s.config.write().pens_config.shaper_config.builder_type = ShapeBuilderType::Polyline;
        for (i, &point) in points.iter().enumerate() {
            s.down(point);
            s.up(point);
            if discard && i == 1 {
                s.press(Vector2::new(500.0, 100.0), Vector2::new(600.0, 200.0));
                s.discard();
            }
        }
        let _ = s.engine.handle_pen_event(
            PenEvent::KeyPressed {
                keyboard_key: KeyboardKey::CarriageReturn,
                modifier_keys: HashSet::new(),
            },
            None,
            s.time,
        );
        let snapshot = s.engine.take_snapshot();
        assert_eq!(snapshot.stroke_components.len(), 1);
        format!(
            "{:?}",
            snapshot
                .stroke_components
                .values()
                .map(|s| serde_json::to_string(&**s).unwrap())
                .collect::<Vec<_>>()
        )
    };
    // the random seed of the style is not part of the geometry
    let points_of = |s: String| s.split("style").next().unwrap().to_owned();
    assert_eq!(points_of(draw(true)), points_of(draw(false)));
}

#[test]
fn vertical_space() {
    let mut s = Session::with_strokes();
    s.config.write().pens_config.tools_config.style = ToolStyle::VerticalSpace;
    let _ = s.engine.change_pen_style(PenStyle::Tools);
    s.assert_discarded(Vector2::new(50.0, 175.0), Vector2::new(50.0, 900.0));
}

#[test]
fn text_editing_is_kept() {
    let mut s = Session::with_strokes();
    let _ = s.engine.change_pen_style(PenStyle::Typewriter);
    let start = Vector2::new(100.0, 350.0);
    s.down(start);
    s.up(start);
    s.text("abc");
    let before = s.saved();
    // a touch somewhere else
    s.assert_discarded(Vector2::new(600.0, 100.0), Vector2::new(650.0, 140.0));
    s.text("def");
    assert_ne!(s.saved(), before);
    let json = s
        .engine
        .take_snapshot()
        .stroke_components
        .values()
        .map(|s| serde_json::to_string(&**s).unwrap())
        .collect::<String>();
    assert!(json.contains("abcdef"), "{json}");
}
