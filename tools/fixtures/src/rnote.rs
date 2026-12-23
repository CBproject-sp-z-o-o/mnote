//! The parts of the 0.15 file format the fixtures need.
//! See crates/rnote-engine/src/{fileformats,store,strokes,document}.

use flate2::{Compression, write::GzEncoder};
use serde_json::{Value, json};
use std::io::Write;

pub const PAGE_W: f64 = 793.701;
pub const PAGE_H: f64 = 1122.52;

pub fn dp3(v: f64) -> f64 {
    (v * 1000.0).round() / 1000.0
}

pub fn color(r: f64, g: f64, b: f64, a: f64) -> Value {
    json!({"r": r, "g": g, "b": b, "a": a})
}

pub fn affine(x: f64, y: f64) -> Value {
    json!([1.0, 0.0, 0.0, 1.0, dp3(x), dp3(y)])
}

pub fn rectangle(cx: f64, cy: f64, w: f64, h: f64) -> Value {
    json!({"cuboid": {"half_extents": [dp3(w / 2.0), dp3(h / 2.0)]}, "affine": affine(cx, cy)})
}

/// A stroke layer as serialized in `chrono_components`.
pub fn user_layer() -> Value {
    json!({"user_layer": 0})
}

pub struct Doc {
    pages: u32,
    layout: &'static str,
    pattern: &'static str,
    strokes: Vec<(Value, Value)>,
}

impl Doc {
    pub fn new(layout: &'static str, pattern: &'static str) -> Self {
        Self {
            pages: 1,
            layout,
            pattern,
            strokes: Vec::new(),
        }
    }

    pub fn set_pages(&mut self, pages: u32) {
        self.pages = pages.max(1);
    }

    pub fn push(&mut self, layer: Value, stroke: Value) {
        self.strokes.push((layer, stroke));
    }

    #[cfg(test)]
    pub fn len(&self) -> usize {
        self.strokes.len()
    }

    pub fn to_json(&self) -> Value {
        // slot 0 is the slotmap sentinel; odd versions mark occupied slots
        let empty = json!({"value": null, "version": 0});
        let mut stroke_components = vec![empty.clone()];
        let mut chrono_components = vec![empty];
        for (i, (layer, stroke)) in self.strokes.iter().enumerate() {
            stroke_components.push(json!({"value": stroke, "version": 1}));
            chrono_components.push(json!({"value": {"t": i + 1, "layer": layer}, "version": 1}));
        }
        let height = dp3(PAGE_H * self.pages as f64);
        json!({
            "version": "0.15.0",
            "data": {"engine_snapshot": {
                "document": {
                    "config": {
                        "format": {
                            "width": PAGE_W, "height": PAGE_H, "dpi": 96.0,
                            "orientation": "portrait",
                            "border_color": color(0.6, 0.2, 0.8, 1.0),
                            "show_borders": true, "show_origin_indicator": true
                        },
                        "background": {
                            "color": color(1.0, 1.0, 1.0, 1.0),
                            "pattern": self.pattern,
                            "pattern_size": [32.0, 32.0],
                            "pattern_color": color(0.8, 0.9, 1.0, 1.0)
                        },
                        "layout": self.layout
                    },
                    "x": 0.0, "y": 0.0, "width": PAGE_W, "height": height
                },
                "camera": {"offset": [0.0, 0.0], "size": [800.0, 1000.0], "zoom": 1.0},
                "stroke_components": stroke_components,
                "chrono_components": chrono_components,
                "chrono_counter": self.strokes.len()
            }}
        })
    }

    pub fn encode(&self) -> std::io::Result<Vec<u8>> {
        let mut gz = GzEncoder::new(Vec::new(), Compression::new(5));
        gz.write_all(&serde_json::to_vec(&self.to_json())?)?;
        gz.finish()
    }
}
