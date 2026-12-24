//! Documents of many imported PDF pages, which are far larger than what a compressed file
//! suggests. The measurements read the peak memory with `/usr/bin/time -l`.

mod common;

use common::*;
use futures::executor::block_on;
use mnote_ffi::{DocumentHandle, EngineCore, FileKind, ImportKind, ImportOptions};
use rnote_engine::strokes::Stroke;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant};

/// One large document at a time.
fn serial() -> std::sync::MutexGuard<'static, ()> {
    static LOCK: Mutex<()> = Mutex::new(());
    LOCK.lock().unwrap_or_else(PoisonError::into_inner)
}

/// A4 pages full of lines of text.
fn pdf(pages: usize) -> Vec<u8> {
    let surface = cairo::PdfSurface::for_stream(595.0, 842.0, Vec::new()).unwrap();
    let cx = cairo::Context::new(&surface).unwrap();
    cx.set_font_size(10.0);
    for page in 0..pages {
        for line in 0..60 {
            cx.move_to(40.0, 40.0 + 13.0 * f64::from(line));
            cx.show_text(&format!(
                "Page {page}, line {line}: the quick brown fox jumps over the lazy dog {}",
                page * 131 + line as usize * 7
            ))
            .unwrap();
        }
        cx.show_page().unwrap();
    }
    drop(cx);
    *surface.finish_output_stream().unwrap().downcast().unwrap()
}

/// A document with the pages of [pdf] imported as `kind`, `bitmap` or `vector`.
fn imported(pages: usize, kind: &str) -> Arc<DocumentHandle> {
    let config = format!(
        r#"{{"engine":{{"import_prefs":{{"pdf_import_prefs":{{"pages_type":"{kind}"}}}}}}}}"#
    );
    let doc = EngineCore::new().new_document(Some(config), None).unwrap();
    block_on(doc.import(pdf(pages), ImportKind::Pdf, ImportOptions::default())).unwrap();
    doc
}

/// What makes up the images of a document, in drawing order.
fn images(bytes: Vec<u8>) -> Vec<(u32, u32, u64)> {
    let snapshot = load(bytes);
    let mut images: Vec<_> = snapshot
        .stroke_components
        .values()
        .map(|stroke| {
            let Stroke::BitmapImage(bitmap) = &**stroke else {
                panic!("not a bitmap");
            };
            let sum = bitmap.image.data.iter().fold(0_u64, |sum, b| {
                sum.wrapping_mul(1_000_003).wrapping_add(u64::from(*b))
            });
            (bitmap.image.pixel_width, bitmap.image.pixel_height, sum)
        })
        .collect();
    images.sort_unstable();
    images
}

fn save_reopen(pages: usize) {
    let saved = save(&imported(pages, "bitmap"));
    let core = EngineCore::new();
    let open = |data: Vec<u8>, allow_large| {
        block_on(core.open(data, FileKind::Rnote, None, None, allow_large))
    };
    // The app asks the user, when the document is large for this machine.
    let doc = open(saved.clone(), false)
        .or_else(|_| open(saved.clone(), true))
        .unwrap();
    let before = images(saved);
    assert_eq!(before.len(), pages);
    assert_eq!(images(save(&doc)), before);
}

#[test]
fn bitmap_pages_40() {
    let _serial = serial();
    save_reopen(40);
}

#[test]
fn bitmap_pages_100() {
    let _serial = serial();
    save_reopen(100);
}

fn env(name: &str) -> String {
    std::env::var(name).unwrap_or_else(|_| panic!("set {name}"))
}

/// MNOTE_FIXTURE=file MNOTE_PAGES=200 MNOTE_KIND=bitmap: write the file.
#[test]
#[ignore = "writes a fixture"]
fn generate() {
    let doc = imported(env("MNOTE_PAGES").parse().unwrap(), &env("MNOTE_KIND"));
    std::fs::write(env("MNOTE_FIXTURE"), save(&doc)).unwrap();
}

/// The engine's loader alone.
#[test]
#[ignore = "a measurement"]
fn measure_load() {
    let data = std::fs::read(env("MNOTE_FIXTURE")).unwrap();
    let start = Instant::now();
    let snapshot = load(data);
    println!(
        "{} strokes parsed in {:.2?}",
        snapshot.stroke_components.len(),
        start.elapsed()
    );
}

/// Open, then scroll through the whole document. MNOTE_SAVE=1 also saves it.
#[test]
#[ignore = "a measurement"]
fn measure_scroll() {
    let data = std::fs::read(env("MNOTE_FIXTURE")).unwrap();
    let pages: u32 = env("MNOTE_PAGES").parse().unwrap();
    let start = Instant::now();
    let doc = block_on(EngineCore::new().open(data, FileKind::Rnote, None, None, true)).unwrap();
    let id = doc.id();
    println!("opened in {:.2?}", start.elapsed());
    let height = 1200.0;
    for step in 0..pages * 2 {
        let y = f64::from(step) * height / 2.0;
        let seq = set_camera(id, (0.0, y), 1.0, (900.0, 1200.0));
        wait_until("the camera", || {
            Frame::acquire(id, 0).is_some_and(|f| f.view().host_camera_seq >= seq)
        });
        std::thread::sleep(Duration::from_millis(30));
    }
    println!("scrolled after {:.2?}", start.elapsed());
    if std::env::var_os("MNOTE_SAVE").is_some() {
        let start = Instant::now();
        println!("saved {} bytes", save(&doc).len());
        println!("saved in {:.2?}", start.elapsed());
    }
}

/// Drawings as deep as an import takes must be saved and opened again.
#[test]
fn a_deep_imported_drawing_reopens() {
    let _serial = serial();
    let svg = format!(
        r#"<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10">{}<rect width="5" height="5"/>{}</svg>"#,
        r#"<g opacity="0.99" transform="translate(0.001 0)">"#.repeat(510),
        "</g>".repeat(510)
    );
    let core = EngineCore::new();
    let doc = core.new_document(None, None).unwrap();
    block_on(doc.import(svg.into_bytes(), ImportKind::Svg, ImportOptions::default())).unwrap();
    let saved = save(&doc);
    assert_eq!(stroke_count(saved.clone()), 1);
    let reopened = block_on(core.open(saved, FileKind::Rnote, None, None, false)).unwrap();
    assert_eq!(stroke_count(save(&reopened)), 1);
}
