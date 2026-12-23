//! The "text and media" document: scripts, text attributes, fonts, SVG, PDF, bitmap, shapes.

use crate::rnote::{Doc, affine, color, dp3, rectangle, user_layer};
use crate::strokes::{Rng, brush, smooth_style, word};
use base64::{Engine as _, engine::general_purpose::STANDARD};
use hayro::{hayro_interpret, hayro_syntax};
use serde_json::{Value, json};
use std::sync::Arc;

/// A one page PDF (300x200 pt) with text in a base-14 font and some vector shapes.
pub fn test_pdf() -> Vec<u8> {
    let content = "0.9 0.95 1 rg 10 10 280 180 re f\n\
        0.8 0.2 0.2 RG 3 w 20 20 m 100 150 180 10 280 120 c S\n\
        0.2 0.5 0.2 rg 200 130 70 45 re f\n\
        BT /F1 24 Tf 0 0 0 rg 25 160 Td (mnote PDF page) Tj ET\n\
        BT /F1 12 Tf 25 30 Td (The quick brown fox jumps over the lazy dog. 123) Tj ET\n";
    let objects = [
        "<< /Type /Catalog /Pages 2 0 R >>".to_string(),
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>".to_string(),
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 200] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>".to_string(),
        format!("<< /Length {} >>\nstream\n{content}endstream", content.len()),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>".to_string(),
    ];
    let mut pdf = String::from("%PDF-1.7\n");
    let mut offsets = Vec::new();
    for (i, body) in objects.iter().enumerate() {
        offsets.push(pdf.len());
        pdf += &format!("{} 0 obj\n{body}\nendobj\n", i + 1);
    }
    let xref = pdf.len();
    pdf += &format!("xref\n0 {}\n0000000000 65535 f \n", objects.len() + 1);
    for off in offsets {
        pdf += &format!("{off:010} 00000 n \n");
    }
    pdf += &format!(
        "trailer\n<< /Size {} /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n",
        objects.len() + 1
    );
    pdf.into_bytes()
}

/// The first page as SVG, converted like `VectorImage::from_pdf_bytes`.
fn pdf_page_svg(pdf: &[u8]) -> Result<String, Box<dyn std::error::Error>> {
    let pdf = hayro_syntax::Pdf::new(Arc::new(pdf.to_vec())).map_err(|e| format!("{e:?}"))?;
    let page = pdf.pages().get(0).ok_or("no page")?;
    Ok(hayro_svg::convert(
        page,
        &hayro_svg::RenderCache::new(),
        &hayro_interpret::InterpreterSettings::default(),
        &hayro_svg::SvgRenderSettings {
            bg_color: [255, 255, 255, 255],
        },
    ))
}

const SVG: &str = r##"<svg xmlns="http://www.w3.org/2000/svg" width="200" height="120" viewBox="0 0 200 120">
<defs><linearGradient id="fixture-g" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#ff9500"/><stop offset="1" stop-color="#5856d6"/></linearGradient></defs>
<rect x="2" y="2" width="196" height="116" rx="16" fill="url(#fixture-g)" stroke="#000" stroke-width="2"/>
<circle cx="55" cy="50" r="30" fill="#fff" fill-opacity="0.8"/>
<path d="M100 85 L135 25 L170 85 Z" fill="#34c759"/>
<text x="100" y="108" font-family="serif" font-size="16" text-anchor="middle" fill="#fff">SVG text Zażółć</text>
</svg>"##;

fn vectorimage(svg: &str, intrinsic: (f64, f64), x: f64, y: f64, w: f64, h: f64) -> Value {
    json!({"vectorimage": {
        "svg_data": svg,
        "intrinsic_size": [intrinsic.0, intrinsic.1],
        "rectangle": rectangle(x + w / 2.0, y + h / 2.0, w, h)
    }})
}

fn bitmapimage(x: f64, y: f64, w: f64, h: f64) -> Value {
    let (pw, ph) = (96_u32, 64_u32);
    let mut data = Vec::with_capacity((pw * ph * 4) as usize);
    for py in 0..ph {
        for px in 0..pw {
            let check = if (px / 16 + py / 16) % 2 == 0 {
                255
            } else {
                96
            };
            data.extend([(px * 255 / pw) as u8, (py * 255 / ph) as u8, check, 255]);
        }
    }
    json!({"bitmapimage": {
        "image": {
            "data": STANDARD.encode(data),
            "rectangle": rectangle(pw as f64 / 2.0, ph as f64 / 2.0, pw as f64, ph as f64),
            "pixel_width": pw, "pixel_height": ph,
            "memory_format": "R8g8b8a8Premultiplied"
        },
        "rectangle": rectangle(x + w / 2.0, y + h / 2.0, w, h)
    }})
}

/// A text stroke. `marks` are (substring, attribute), converted to UTF-8 byte ranges.
fn text(text: &str, x: f64, y: f64, family: &str, size: f64, marks: &[(&str, Value)]) -> Value {
    let attributes: Vec<Value> = marks
        .iter()
        .map(|(part, attribute)| {
            let start = text.find(part).expect("marked substring");
            json!({"range": {"start": start, "end": start + part.len()}, "attribute": attribute})
        })
        .collect();
    json!({"textstroke": {
        "text": text,
        "affine": affine(x, y),
        "text_style": {
            "font_family": family, "font_size": size, "font_weight": 500, "font_style": "regular",
            "color": color(0.0, 0.0, 0.0, 1.0), "max_width": 700.0, "alignment": "start",
            "ranged_text_attributes": attributes
        }
    }})
}

fn shape(shape: Value, style: Value) -> Value {
    json!({"shapestroke": {"shape": shape, "style": style}})
}

fn rough(stroke: Value, fill: Value) -> Value {
    json!({"rough": {
        "stroke_color": stroke, "stroke_width": 2.4, "fill_color": fill,
        "fill_style": "hachure", "hachure_angle": -41.0, "seed": 12345
    }})
}

pub fn document(pdf: &[u8], seed: u64) -> Result<Doc, Box<dyn std::error::Error>> {
    let mut doc = Doc::new("fixed_size", "grid");
    let mut add_text = |s: Value| doc.push(user_layer(), s);
    let bold = json!({"font_weight": 800});
    let italic = json!({"font_style": "italic"});
    let underline = json!({"underline": true});
    let strike = json!({"strikethrough": true});

    add_text(text(
        "Latin: plain bold italic underline strike",
        40.0,
        30.0,
        "sans-serif",
        24.0,
        &[
            ("bold", bold),
            ("italic", italic),
            ("underline", underline),
            ("strike", strike),
        ],
    ));
    for (i, line) in [
        "Polish: Zażółć gęślą jaźń. ŁÓDŹ ŚWIĘTO",
        "Arabic: مرحبا بالعالم، هذا اختبار",
        "CJK: 你好，世界。こんにちは、カタカナ",
        "Korean: 안녕하세요 세계",
        "Emoji: 😀 📝 🎨 🚀 👨‍👩‍👧 🇵🇱 ✍🏽",
    ]
    .iter()
    .enumerate()
    {
        add_text(text(line, 40.0, 70.0 + 42.0 * i as f64, "serif", 24.0, &[]));
    }
    // generic families and the four fonts bundled with rnote (crates/rnote-engine/data/fonts)
    for (i, family) in [
        "serif",
        "sans-serif",
        "monospace",
        "Virgil 3 YOFF",
        "TT2020Base",
        "Grape Nuts",
        "OpenDyslexic",
    ]
    .iter()
    .enumerate()
    {
        let line = format!("{family}: Sphinx of black quartz, judge my vow 123");
        add_text(text(
            &line,
            40.0,
            290.0 + 38.0 * i as f64,
            family,
            16.0,
            &[],
        ));
    }

    doc.push(
        json!("image"),
        vectorimage(SVG, (200.0, 120.0), 40.0, 580.0, 250.0, 150.0),
    );
    doc.push(
        json!("image"),
        vectorimage(
            &pdf_page_svg(pdf)?,
            (300.0, 200.0),
            320.0,
            580.0,
            420.0,
            280.0,
        ),
    );
    doc.push(json!("image"), bitmapimage(40.0, 750.0, 240.0, 160.0));

    let black = color(0.0, 0.0, 0.0, 1.0);
    let blue = color(0.1, 0.3, 0.8, 1.0);
    let smooth = || smooth_style(3.0, blue.clone(), "const");
    let none = color(0.0, 0.0, 0.0, 0.0);
    let yellow = color(1.0, 0.85, 0.2, 1.0);
    let shapes = [
        shape(
            json!({"rect": rectangle(90.0, 960.0, 100.0, 60.0)}),
            smooth(),
        ),
        shape(
            json!({"ellipse": {"radii": [55.0, 35.0], "affine": affine(220.0, 960.0)}}),
            rough(black.clone(), yellow),
        ),
        shape(
            json!({"line": {"start": [300.0, 930.0], "end": [380.0, 990.0]}}),
            smooth(),
        ),
        shape(
            json!({"arrow": {"start": [400.0, 990.0], "tip": [480.0, 930.0]}}),
            smooth(),
        ),
        shape(
            json!({"polygon": {"start": [510.0, 990.0], "path": [[550.0, 920.0], [600.0, 990.0]]}}),
            rough(black, none),
        ),
        shape(
            json!({"polyline": {"start": [620.0, 990.0], "path": [[645.0, 930.0], [670.0, 990.0], [695.0, 930.0]]}}),
            smooth(),
        ),
        shape(
            json!({"quadbez": {"start": [60.0, 1060.0], "cp": [120.0, 1000.0], "end": [180.0, 1060.0]}}),
            smooth(),
        ),
        shape(
            json!({"cubbez": {"start": [210.0, 1040.0], "cp1": [260.0, 1000.0], "cp2": [290.0, 1100.0], "end": [340.0, 1040.0]}}),
            smooth(),
        ),
    ];
    for s in shapes {
        doc.push(user_layer(), s);
    }

    // handwriting and a textured stroke, then a highlighter over the first
    let mut rng = Rng(seed);
    let mut x = 370.0;
    for _ in 0..4 {
        let (points, end) = word(&mut rng, x, 1050.0);
        doc.push(
            user_layer(),
            brush(
                &points,
                smooth_style(2.0, color(0.0, 0.0, 0.0, 1.0), "linear"),
            ),
        );
        x = end + 12.0;
    }
    let wave = |y: f64| -> Vec<(f64, f64, f64)> {
        (0..=40)
            .map(|i| {
                let t = i as f64 / 40.0;
                (
                    dp3(360.0 + 320.0 * t),
                    y + 6.0 * (t * 12.0).sin(),
                    0.3 + 0.6 * t,
                )
            })
            .collect()
    };
    let textured = json!({"textured": {
        "seed": 99, "stroke_width": 12.0, "stroke_color": color(0.3, 0.3, 0.3, 1.0),
        "density": 5.0, "distribution": "Normal", "pressure_curve": "linear"
    }});
    doc.push(user_layer(), brush(&wave(1090.0), textured));
    doc.push(
        json!("highlighter"),
        brush(
            &[(365.0, 1043.0, 1.0), (x, 1043.0, 1.0)],
            smooth_style(18.0, color(1.0, 0.9, 0.0, 0.45), "const"),
        ),
    );
    Ok(doc)
}
