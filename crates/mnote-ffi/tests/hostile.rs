//! Files are untrusted input: every broken one gets an error, with bounded memory. An abort, for
//! example from a stack overflow, would take the whole test binary down.

mod common;

use common::*;
use flate2::Compression;
use flate2::read::MultiGzDecoder;
use flate2::write::GzEncoder;
use futures::executor::block_on;
use mnote_ffi::{
    EngineCore, ExportSpec, FileKind, ImportKind, ImportOptions, MnoteError, source_format_version,
};
use std::alloc::{GlobalAlloc, Layout, System};
use std::io::{Read, Write};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Mutex, MutexGuard};

static LIVE: AtomicUsize = AtomicUsize::new(0);
static PEAK: AtomicUsize = AtomicUsize::new(0);

struct Peak;

// SAFETY: forwards to the system allocator.
unsafe impl GlobalAlloc for Peak {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        let live = LIVE.fetch_add(layout.size(), Ordering::Relaxed) + layout.size();
        PEAK.fetch_max(live, Ordering::Relaxed);
        unsafe { System.alloc(layout) }
    }
    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        LIVE.fetch_sub(layout.size(), Ordering::Relaxed);
        unsafe { System.dealloc(ptr, layout) }
    }
}

#[global_allocator]
static ALLOCATOR: Peak = Peak;

/// The memory measurement is of the whole process.
fn serial() -> MutexGuard<'static, ()> {
    static SERIAL: Mutex<()> = Mutex::new(());
    SERIAL.lock().unwrap_or_else(|e| e.into_inner())
}

fn gzip(data: &[u8]) -> Vec<u8> {
    let mut encoder = GzEncoder::new(Vec::new(), Compression::fast());
    encoder.write_all(data).unwrap();
    encoder.finish().unwrap()
}

fn open_result(data: Vec<u8>, kind: FileKind) -> Result<(), MnoteError> {
    block_on(EngineCore::new().open(data, kind, None, None, false)).map(|_| ())
}

#[track_caller]
fn refused(what: &str, data: Vec<u8>, kind: FileKind) {
    let result = open_result(data, kind);
    assert!(
        matches!(result, Err(MnoteError::Load { .. })),
        "{what}: {result:?}"
    );
}

/// One of each family of loaders: current, converting once, and converting all the way.
const VERSIONS: [&str; 5] = ["0.15.0", "0.13.0", "0.9.0", "0.6.0", "0.5.0"];

fn rnote(version: &str, data: &str) -> Vec<u8> {
    gzip(format!(r#"{{"version":"{version}","data":{data}}}"#).as_bytes())
}

/// The proof of concept of RUSTSEC-2026-0650.
fn nested_raw_value(layers: usize) -> String {
    let mut nested = "1".to_string();
    for _ in 0..layers {
        let text = format!("{}{nested}{}", "[".repeat(120), "]".repeat(120))
            .replace('\\', "\\u005c")
            .replace('"', "\\u0022");
        nested = format!(r#"{{"$serde_json::private::RawValue":"{text}"}}"#);
    }
    nested
}

#[test]
fn deeply_nested_json() {
    let _serial = serial();
    let arrays = format!("{}{}", "[".repeat(200_000), "]".repeat(200_000));
    let objects = format!("{}1{}", r#"{"a":"#.repeat(200_000), "}".repeat(200_000));
    let raw = nested_raw_value(400);
    for version in VERSIONS {
        // Without serde_json's raw_value feature this is a plain object, which may be ignored.
        let _ = open_result(rnote(version, &raw), FileKind::Rnote);
        let _ = open_result(
            rnote(version, &format!(r#"{{"engine_snapshot":{raw}}}"#)),
            FileKind::Rnote,
        );
        for (what, nested) in [("arrays", &arrays), ("objects", &objects)] {
            refused(what, rnote(version, nested), FileKind::Rnote);
            refused(
                what,
                rnote(version, &format!(r#"{{"engine_snapshot":{nested}}}"#)),
                FileKind::Rnote,
            );
        }
    }
    refused("top level", gzip(raw.as_bytes()), FileKind::Rnote);
}

#[test]
fn broken_and_truncated_gzip() {
    let _serial = serial();
    for name in ["v0-6-0-test.rnote", "v0-15-0-test.rnote"] {
        let file = test_file(name);
        for len in [0, 3, 10, file.len() / 2, file.len() - 5] {
            refused(name, file[..len].to_vec(), FileKind::Rnote);
            refused(name, file[..len].to_vec(), FileKind::Xopp);
        }
    }
    refused(
        "not gzip",
        b"{\"version\":\"0.15.0\"}".to_vec(),
        FileKind::Rnote,
    );
}

/// `size` bytes of white space in a few MB.
fn bomb(size: u64) -> Vec<u8> {
    let block = vec![b' '; 1 << 20];
    let mut encoder = GzEncoder::new(Vec::new(), Compression::fast());
    encoder.write_all(b"{\"data\":").unwrap();
    for _ in 0..size.div_ceil(block.len() as u64) {
        encoder.write_all(&block).unwrap();
    }
    encoder.finish().unwrap()
}

#[test]
fn a_bomb_beyond_the_memory_budget_asks_first() {
    let _serial = serial();
    let budget = EngineCore::new().large_document_bytes();
    assert!(budget >= 512 << 20, "{budget}");
    let data = bomb(budget);

    for kind in [FileKind::Rnote, FileKind::Xopp] {
        let before = LIVE.load(Ordering::Relaxed);
        PEAK.store(before, Ordering::Relaxed);
        let result = open_result(data.clone(), kind);
        assert!(
            matches!(result, Err(MnoteError::TooLarge { decompressed_bytes, .. })
                if decompressed_bytes > budget),
            "{kind:?}: {result:?}"
        );
        let used = PEAK.load(Ordering::Relaxed) - before;
        assert!(used < 200 << 20, "{kind:?} took {} MiB", used >> 20);
    }
    // Below the budget it is read, and is no document.
    assert!(source_format_version(bomb(100 << 20)).is_err());
    refused("small bomb", bomb(100 << 20), FileKind::Rnote);
    refused("small bomb", bomb(100 << 20), FileKind::Xopp);
}

#[test]
fn numbers_out_of_range_and_wrong_types() {
    let _serial = serial();
    let mut json = String::new();
    MultiGzDecoder::new(&test_file("v0-15-0-test.rnote")[..])
        .read_to_string(&mut json)
        .unwrap();
    // The control: the unchanged file opens.
    open_result(gzip(json.as_bytes()), FileKind::Rnote).unwrap();

    let width = json.find(r#""width":"#).unwrap() + r#""width":"#.len();
    let end = width + json[width..].find([',', '}']).unwrap();
    let with_width =
        |value: &str| gzip(format!("{}{value}{}", &json[..width], &json[end..]).as_bytes());
    for value in [
        "1e400", "-1e400", "NaN", "Infinity", "\"NaN\"", "null", "[1]", "{}",
    ] {
        refused(value, with_width(value), FileKind::Rnote);
    }
    // In range for JSON: it may open, but must not take the process down.
    for value in ["1e300", "-1e300", "0", "-5", "18446744073709551615"] {
        if let Ok(doc) =
            block_on(EngineCore::new().open(with_width(value), FileKind::Rnote, None, None, false))
        {
            set_camera(doc.id(), (0.0, 0.0), 1.0, (800.0, 600.0));
            let _ = block_on(doc.page_bounds());
            let _ = block_on(doc.thumbnail(64, None));
            block_on(doc.flush()).unwrap();
        }
    }
    for version in VERSIONS {
        for data in ["5", "\"x\"", "[]", "{}", r#"{"engine_snapshot":7}"#] {
            refused(data, rnote(version, data), FileKind::Rnote);
        }
    }
    for text in [
        r#"{"version":15,"data":{}}"#,
        r#"{"version":"99999999999999999999.0.0","data":{}}"#,
        r#"{"data":{}}"#,
        "[]",
    ] {
        refused(text, gzip(text.as_bytes()), FileKind::Rnote);
    }
}

#[test]
fn hostile_xopp() {
    let _serial = serial();
    let xopp = |body: &str| gzip(format!("<?xml version=\"1.0\"?>{body}").as_bytes());
    let nested = format!("{}{}", "<a>".repeat(200_000), "</a>".repeat(200_000));
    refused("nested", xopp(&nested), FileKind::Xopp);
    refused(
        "nested page",
        xopp(&format!(
            "<xournal><page width=\"100\" height=\"100\">{nested}</page></xournal>"
        )),
        FileKind::Xopp,
    );
    refused(
        "doctype",
        xopp("<!DOCTYPE a [<!ENTITY b \"c\">]><a>&b;</a>"),
        FileKind::Xopp,
    );
    refused("open tag", xopp("<xournal><page"), FileKind::Xopp);
    refused(
        "wrong type",
        xopp("<xournal><page width=\"wide\" height=\"100\"/></xournal>"),
        FileKind::Xopp,
    );
    for size in ["1e400", "NaN", "inf", "-1", "1e300"] {
        let file = xopp(&format!(
            "<xournal><page width=\"{size}\" height=\"{size}\">\
             <background type=\"solid\" color=\"#ffffffff\" style=\"plain\"/><layer/></page></xournal>"
        ));
        // Either way, without taking the process down.
        if let Ok(doc) = block_on(EngineCore::new().open(file, FileKind::Xopp, None, None, false)) {
            let _ = block_on(doc.page_bounds());
            block_on(doc.flush()).unwrap();
        }
    }
}

/// SVG is XML inside the file, parsed again when it is drawn.
#[test]
fn deeply_nested_svg_images() {
    let _serial = serial();
    let svg = |depth: usize| {
        format!(
            "<svg xmlns='http://www.w3.org/2000/svg' width='10' height='10'>{}<rect width='5' height='5'/>{}</svg>",
            "<g>".repeat(depth),
            "</g>".repeat(depth)
        )
    };
    let import = |doc: &mnote_ffi::DocumentHandle, data: String| {
        block_on(doc.import(data.into_bytes(), ImportKind::Svg, ImportOptions::default()))
    };
    let (doc, _) = new_document();
    import(&doc, svg(3)).unwrap();
    let mut json = String::new();
    MultiGzDecoder::new(&save(&doc)[..])
        .read_to_string(&mut json)
        .unwrap();
    let start = json.find(r#""svg_data":""#).unwrap() + r#""svg_data":""#.len();
    let mut end = start;
    while json.as_bytes()[end] != b'"' || json.as_bytes()[end - 1] == b'\\' {
        end += 1;
    }

    for depth in [2_000, 200_000] {
        assert!(import(&doc, svg(depth)).is_err(), "imported depth {depth}");
        let file = gzip(format!("{}{}{}", &json[..start], svg(depth), &json[end..]).as_bytes());
        // Either way, without taking the process down.
        if let Ok(opened) =
            block_on(EngineCore::new().open(file, FileKind::Rnote, None, None, false))
        {
            set_camera(opened.id(), (0.0, 0.0), 1.0, (800.0, 600.0));
            let _ = block_on(opened.thumbnail(64, None));
            let _ = block_on(opened.export(ExportSpec::Document {
                title: "t".into(),
                prefs_json: None,
            }));
            block_on(opened.flush()).unwrap();
            // Let the render tasks run.
            std::thread::sleep(std::time::Duration::from_millis(500));
        }
    }
}

/// `<use>` chains recurse in the SVG renderer without any XML nesting.
#[test]
fn long_svg_use_chains() {
    let _serial = serial();
    let links: String = (0..200_000)
        .map(|i| format!("<g id='g{i}'><use href='#g{}'/></g>", i + 1))
        .collect();
    let svg = format!(
        "<svg xmlns='http://www.w3.org/2000/svg' width='10' height='10'>{links}<g id='g200000'><rect width='5' height='5'/></g></svg>"
    );
    let (doc, _) = new_document();
    // Either way, without taking the process down.
    let _ = block_on(doc.import(svg.into_bytes(), ImportKind::Svg, ImportOptions::default()));
    let _ = block_on(doc.thumbnail(64, None));
}

#[test]
fn escaped_and_entity_nesting() {
    let _serial = serial();
    let svg_file = |svg: &str| {
        rnote(
            "0.15.0",
            &format!(r#"{{"engine_snapshot":{{"x":[{{"svg_data":"{svg}"}}]}}}}"#),
        )
    };
    // The same nesting, with the characters written as escapes.
    let escaped = format!(
        "{}{}",
        r"\u003cg\u003e".repeat(100_000),
        r"\u003c/g\u003e".repeat(100_000)
    );
    refused("escaped", svg_file(&escaped), FileKind::Rnote);
    let entities = "<!DOCTYPE svg [<!ENTITY a '<g><g><g>'>]><svg/>";
    refused("entities", svg_file(entities), FileKind::Rnote);

    // Files with an ordinary document type still import.
    let (doc, _) = new_document();
    let ordinary = "<!DOCTYPE svg PUBLIC \"-//W3C//DTD SVG 1.1//EN\" \"http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd\">\
        <svg xmlns='http://www.w3.org/2000/svg' width='10' height='10'><rect width='5' height='5'/></svg>";
    block_on(doc.import(
        ordinary.as_bytes().to_vec(),
        ImportKind::Svg,
        ImportOptions::default(),
    ))
    .unwrap();
    // Text which only looks like markup is nobody's business.
    doc.insert_text("<!<a><b>".repeat(600), None);
    let (reopened, _) = open(save(&doc));
    block_on(reopened.flush()).unwrap();
}
