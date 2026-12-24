//! The text cursor must stay valid while the text below it changes.

use parry2d_f64::math::Vector2;
use rnote_compose::PenEvent;
use rnote_compose::penevent::{KeyboardKey, ModifierKey};
use rnote_compose::penpath::Element;
use rnote_engine::Engine;
use rnote_engine::engine::{EngineConfig, EngineConfigShared, Presentation};
use rnote_engine::pens::PenStyle;
use rnote_engine::strokes::Stroke;
use rnote_engine::strokes::textstroke::{FontStyle, TextAttribute};
use std::collections::HashSet;
use std::time::{Duration, Instant};
use unicode_segmentation::UnicodeSegmentation;

struct Host {
    engine: Engine,
    presentation: Presentation,
    time: Instant,
}

impl Host {
    fn new() -> Self {
        let config = EngineConfigShared::from(EngineConfig::default());
        let mut engine = Engine::default();
        let _rx = engine.take_engine_tasks_rx().unwrap();
        let _ = engine.install_config(&config, None);
        let _ = engine.camera_set_size(Vector2::new(1200.0, 900.0));
        let _ = engine.change_pen_style(PenStyle::Typewriter);
        Self {
            engine,
            presentation: Presentation::default(),
            time: Instant::now(),
        }
    }

    fn event(&mut self, event: PenEvent) {
        self.time += Duration::from_millis(8);
        let _ = self.engine.handle_pen_event(event, None, self.time);
    }

    fn down(&mut self, x: f64, y: f64) {
        self.event(PenEvent::Down {
            element: Element::new(Vector2::new(x, y), 0.5),
            modifier_keys: HashSet::new(),
        });
    }

    fn up(&mut self, x: f64, y: f64) {
        self.event(PenEvent::Up {
            element: Element::new(Vector2::new(x, y), 0.5),
            modifier_keys: HashSet::new(),
        });
    }

    fn click(&mut self, x: f64, y: f64) {
        self.down(x, y);
        self.up(x, y);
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

    fn present(&mut self) {
        let viewport = self.engine.camera.viewport();
        self.engine.present(viewport, &mut self.presentation);
    }
}

#[test]
fn undo_below_the_cursor() {
    let mut host = Host::new();
    host.click(100.0, 100.0);
    let _ = host
        .engine
        .insert_text("é".to_string(), Some(Vector2::new(100.0, 100.0)));
    host.text("é");
    host.click(108.0, 100.0);
    host.key(KeyboardKey::CarriageReturn, &[]);
    let _ = host.engine.undo(Instant::now());
    host.key(KeyboardKey::Escape, &[]);
    host.text("x");
    host.key(KeyboardKey::BackSpace, &[]);
    // until the text stroke is gone
    for _ in 0..8 {
        let _ = host.engine.undo(Instant::now());
        host.present();
        host.text("é");
        let _ = host.engine.undo(Instant::now());
        host.key(KeyboardKey::Delete, &[]);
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
}

#[test]
fn random_typewriter_edits() {
    const TEXTS: [&str; 10] = [
        "a",
        " ",
        "é",
        "e\u{301}",
        "\u{301}",
        "👩‍👩‍👧",
        "🇵🇱",
        "漢字 かな",
        "word and another\nline",
        "\r\n",
    ];
    const KEYS: [KeyboardKey; 14] = [
        KeyboardKey::Unicode('ą'),
        KeyboardKey::Unicode('a'),
        KeyboardKey::BackSpace,
        KeyboardKey::Delete,
        KeyboardKey::HorizontalTab,
        KeyboardKey::CarriageReturn,
        KeyboardKey::NavLeft,
        KeyboardKey::NavRight,
        KeyboardKey::NavUp,
        KeyboardKey::NavDown,
        KeyboardKey::Home,
        KeyboardKey::End,
        KeyboardKey::Escape,
        KeyboardKey::Unicode('🙂'),
    ];
    let steps: usize = std::env::var("STEPS")
        .ok()
        .and_then(|s| s.parse().ok())
        .unwrap_or(1500);

    for seed in [1, 2, 3, 4] {
        let mut random = Random(0x9E37_79B9_7F4A_7C15 ^ seed);
        let mut host = Host::new();

        for _ in 0..steps {
            let (x, y) = (
                90.0 + random.below(200) as f64,
                90.0 + random.below(120) as f64,
            );
            match random.below(20) {
                0 => host.click(x, y),
                1 => {
                    // drag, to select or to move
                    host.down(x, y);
                    host.down(x + random.below(120) as f64, y + random.below(60) as f64);
                    host.up(x, y);
                }
                2 => {
                    let text = TEXTS[random.below(TEXTS.len())];
                    let _ = host
                        .engine
                        .insert_text(text.to_string(), Some(Vector2::new(x, y)));
                }
                3 => host.text(TEXTS[random.below(TEXTS.len())]),
                4..=8 => {
                    let modifiers: &[ModifierKey] = match random.below(4) {
                        0 => &[ModifierKey::KeyboardShift],
                        1 => &[ModifierKey::KeyboardCtrl],
                        2 => &[ModifierKey::KeyboardShift, ModifierKey::KeyboardCtrl],
                        _ => &[],
                    };
                    host.key(KEYS[random.below(KEYS.len())], modifiers);
                }
                9 | 10 => {
                    let _ = host.engine.undo(Instant::now());
                }
                11 => {
                    let _ = host.engine.redo(Instant::now());
                }
                12 => {
                    let attribute = match random.below(3) {
                        0 => TextAttribute::Underline(true),
                        1 => TextAttribute::FontSize(8.0 + random.below(40) as f64),
                        _ => TextAttribute::Style(FontStyle::Italic),
                    };
                    let _ = host.engine.text_selection_toggle_attribute(attribute);
                }
                13 => {
                    let _ = host
                        .engine
                        .text_selection_add_attribute(TextAttribute::FontWeight(700));
                }
                14 => {
                    let _ = host.engine.text_selection_remove_attributes();
                }
                15 => {
                    if random.below(2) == 0 {
                        host.engine.text_select_closest_word();
                    } else {
                        host.engine.text_select_closest_line();
                    }
                }
                16 => {
                    let size = 8.0 + random.below(60) as f64;
                    let _ = host
                        .engine
                        .text_selection_change_style(|style| style.font_size = size);
                }
                17 => {
                    let _ = host
                        .engine
                        .fetch_clipboard_content()
                        .try_recv()
                        .expect("sent at once");
                }
                18 => {
                    if random.below(3) == 0 {
                        let _ = host
                            .engine
                            .cut_clipboard_content()
                            .try_recv()
                            .expect("sent at once");
                    }
                }
                _ => host.present(),
            }
        }
        host.present();
    }
}

fn texts(engine: &Engine) -> Vec<String> {
    engine
        .take_snapshot()
        .stroke_components
        .values()
        .filter_map(|stroke| match stroke.as_ref() {
            Stroke::TextStroke(textstroke) => Some(textstroke.text.clone()),
            _ => None,
        })
        .collect()
}

/// Typed text ends up in the typed order, also when it joins its neighbours into one grapheme.
#[test]
fn typing_in_the_middle_of_a_text() {
    const CASES: [(&str, &str, &str); 10] = [
        ("क", "\u{94d}x", "त"),
        ("x", "क\u{94d}त\u{93f}", "y"),
        ("👨", "\u{200d}x", "👩"),
        ("a", "👩‍👩‍👧 b", "c"),
        ("🇵🇱", "🇫🇷x", "🇩🇪"),
        ("\u{1100}", "\u{1161}\u{11a8}x", "b"),
        ("\u{1100}\u{1161}", "\u{11a8}\u{1100}", "\u{1102}\u{1161}"),
        ("e", "\u{301}x", "f"),
        ("ab", "\u{301}\u{302}y", "cd"),
        ("a", "\u{1f3fd}\u{fe0f}z", "👍"),
    ];
    for (prefix, typed, suffix) in CASES {
        // one character at a time as text or as key presses, and all at once
        for way in 0..3 {
            let mut host = Host::new();
            let _ = host.engine.insert_text(
                format!("{prefix}{suffix}"),
                Some(Vector2::new(100.0, 100.0)),
            );
            for _ in suffix.graphemes(true) {
                host.key(KeyboardKey::NavLeft, &[]);
            }
            match way {
                0 => typed.chars().for_each(|c| host.text(&c.to_string())),
                1 => typed
                    .chars()
                    .for_each(|c| host.key(KeyboardKey::Unicode(c), &[])),
                _ => host.text(typed),
            }
            assert_eq!(
                texts(&host.engine),
                [format!("{prefix}{typed}{suffix}")],
                "{prefix:?} {typed:?} {suffix:?} way {way}"
            );
        }
    }
}
