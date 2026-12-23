//! Handwriting-like brush strokes: joined loops of varying height with a pressure envelope.

use crate::rnote::{Doc, PAGE_H, PAGE_W, color, dp3, user_layer};
use serde_json::{Value, json};
use std::f64::consts::TAU;

/// SplitMix64, so files do not change with a dependency update.
pub struct Rng(pub u64);

impl Rng {
    pub fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }

    pub fn range(&mut self, lo: f64, hi: f64) -> f64 {
        lo + (self.next() >> 11) as f64 / (1_u64 << 53) as f64 * (hi - lo)
    }
}

pub fn smooth_style(width: f64, stroke_color: Value, pressure_curve: &str) -> Value {
    json!({"smooth": {
        "stroke_width": width, "stroke_color": stroke_color, "fill_color": null,
        "pressure_curve": pressure_curve, "line_style": "solid", "line_cap": "rounded"
    }})
}

/// A brush stroke through `points` given as (x, y, pressure).
pub fn brush(points: &[(f64, f64, f64)], style: Value) -> Value {
    let element = |p: &(f64, f64, f64)| json!({"pos": [dp3(p.0), dp3(p.1)], "pressure": dp3(p.2)});
    let segments: Vec<Value> = points[1..]
        .iter()
        .map(|p| json!({"lineto": {"end": element(p)}}))
        .collect();
    json!({"brushstroke": {"path": {"start": element(&points[0]), "segments": segments}, "style": style}})
}

/// One joined "word" starting at (x, baseline). Returns the points and the end x.
pub fn word(rng: &mut Rng, x: f64, baseline: f64) -> (Vec<(f64, f64, f64)>, f64) {
    let letters = 1 + rng.next() % 5;
    let mut points = Vec::new();
    let mut left = x;
    for _ in 0..letters {
        let advance = rng.range(6.0, 11.0);
        // now and then an ascender or descender
        let height = match rng.next() % 8 {
            0 => rng.range(16.0, 22.0),
            1 => rng.range(-10.0, -6.0),
            _ => rng.range(6.0, 11.0),
        };
        let slant = rng.range(0.15, 0.35);
        let loopiness = rng.range(1.5, 4.0);
        for i in 0..8 {
            let t = i as f64 / 8.0;
            let lift = (1.0 - (TAU * t).cos()) / 2.0 * height;
            points.push((
                left + advance * t - loopiness * (TAU * t).sin()
                    + slant * lift
                    + rng.range(-0.3, 0.3),
                baseline - lift + rng.range(-0.3, 0.3),
                0.0,
            ));
        }
        left += advance;
    }
    points.push((left, baseline, 0.0));
    let n = (points.len() - 1) as f64;
    let base = rng.range(0.45, 0.7);
    for (i, p) in points.iter_mut().enumerate() {
        // ramp in and out, heavier downstrokes, a little noise
        let envelope = ((i as f64 / n) * TAU / 2.0).sin().max(0.0).powf(0.35);
        let wave = 0.25 * (i as f64 * TAU / 8.0).sin();
        p.2 = ((base + wave) * envelope + rng.range(-0.04, 0.04)).clamp(0.05, 1.0);
    }
    (points, left)
}

pub fn document(n: usize, seed: u64) -> Doc {
    const MARGIN: f64 = 50.0;
    const LINE: f64 = 32.0;
    let mut rng = Rng(seed);
    let mut doc = Doc::new("continuous_vertical", "lines");
    let inks = [
        color(0.0, 0.0, 0.0, 1.0),
        color(0.1, 0.2, 0.6, 1.0),
        color(0.6, 0.1, 0.1, 1.0),
    ];
    let (mut x, mut baseline, mut page) = (MARGIN, MARGIN + LINE, 0_u32);
    for _ in 0..n {
        if x > PAGE_W - MARGIN - 70.0 {
            x = MARGIN;
            baseline += LINE;
            if baseline > (page + 1) as f64 * PAGE_H - MARGIN {
                page += 1;
                baseline = page as f64 * PAGE_H + MARGIN + LINE;
            }
        }
        let (points, end) = word(&mut rng, x, baseline);
        let ink = inks[(rng.next() % 3) as usize].clone();
        let width = dp3(rng.range(1.4, 2.6));
        doc.push(
            user_layer(),
            brush(&points, smooth_style(width, ink, "linear")),
        );
        x = end + rng.range(8.0, 14.0);
    }
    doc.set_pages(page + 1);
    doc
}
