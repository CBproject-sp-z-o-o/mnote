//! The gate of the engine interface: files, ordering, lifetimes, panics, leaks, many documents.

mod common;

use common::*;
use futures::executor::block_on;
use mnote_ffi::capi::MnotePenPhase::{Down, Move, Up};
use mnote_ffi::capi::mnote_pen_discard;
use mnote_ffi::frame::MnoteOverlayKind;
use mnote_ffi::{EditKey, ImportKind, ImportOptions, KeyModifiers, MnoteError, PenStyle, TextAttr};
use rnote_engine::strokes::Stroke;
use std::alloc::{GlobalAlloc, Layout, System};
use std::sync::atomic::{AtomicIsize, Ordering};
use std::sync::{Mutex, MutexGuard};

/// Live bytes of Rust allocations.
static LIVE: AtomicIsize = AtomicIsize::new(0);

struct Counting;

// SAFETY: forwards to the system allocator.
unsafe impl GlobalAlloc for Counting {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        LIVE.fetch_add(layout.size() as isize, Ordering::Relaxed);
        unsafe { System.alloc(layout) }
    }
    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        LIVE.fetch_sub(layout.size() as isize, Ordering::Relaxed);
        unsafe { System.dealloc(ptr, layout) }
    }
}

#[global_allocator]
static ALLOCATOR: Counting = Counting;

/// The leak test counts threads and memory of the process, so tests run one at a time.
fn serial() -> MutexGuard<'static, ()> {
    static SERIAL: Mutex<()> = Mutex::new(());
    SERIAL.lock().unwrap_or_else(|e| e.into_inner())
}

fn thread_count() -> usize {
    unsafe extern "C" {
        static mach_task_self_: u32;
        fn task_threads(task: u32, list: *mut *mut u32, count: *mut u32) -> i32;
        fn vm_deallocate(task: u32, address: usize, size: usize) -> i32;
        fn mach_port_deallocate(task: u32, name: u32) -> i32;
    }
    let mut list = std::ptr::null_mut();
    let mut count = 0;
    // SAFETY: the list and its ports are released as documented.
    unsafe {
        assert_eq!(task_threads(mach_task_self_, &mut list, &mut count), 0);
        for i in 0..count as usize {
            mach_port_deallocate(mach_task_self_, *list.add(i));
        }
        vm_deallocate(mach_task_self_, list as usize, count as usize * 4);
    }
    count as usize
}

#[test]
fn file_tests_draw_save_reopen() {
    let _serial = serial();
    for name in FILES {
        let (doc, events) = open(test_file(name));
        assert!(doc.source_format_version().is_some(), "{name}");
        let before = stroke_count(test_file(name));

        // The view of the file, adopted like a host does.
        let first = settled_frame(doc.id(), 0);
        assert!(first.view().image_count > 0, "{name}: no images");
        assert!(first.view().camera_revision > 0);
        let camera = first.view().camera;
        let seq = draw_stroke(doc.id(), (100.0, 100.0));
        let state = block_on(doc.flush()).unwrap();
        assert!(state.applied_command >= seq);
        assert!(state.can_undo, "{name}");
        assert!(state.content_revision > 0, "{name}");

        // Without a host camera the engine's own view converts the samples.
        let frame = settled_frame(doc.id(), seq);
        assert!(frame.view().seq > first.view().seq);
        assert_eq!(frame.view().camera.zoom, camera.zoom);
        assert!(frame.checksum() > 0, "{name}");

        let saved = save(&doc);
        assert_eq!(stroke_count(saved.clone()), before + 1, "{name}");
        let (reopened, _) = open(saved);
        assert_eq!(stroke_count(save(&reopened)), before + 1, "{name}");
        assert_eq!(reopened.source_format_version().as_deref(), Some("0.15.0"));
        assert!(events.errors.lock().unwrap().is_empty(), "{name}");
    }
}

fn bounds_of(stroke: &Stroke) -> (f64, f64, f64, f64) {
    let Stroke::BrushStroke(brush) = stroke else {
        panic!("not a brush stroke")
    };
    let points = brush.path.clone().into_elements();
    let xs = points.iter().map(|e| e.pos[0]);
    let ys = points.iter().map(|e| e.pos[1]);
    (
        xs.clone().fold(f64::MAX, f64::min),
        ys.clone().fold(f64::MAX, f64::min),
        xs.fold(f64::MIN, f64::max),
        ys.fold(f64::MIN, f64::max),
    )
}

#[test]
fn camera_converts_surface_points() {
    let _serial = serial();
    let (doc, _) = new_document();
    let id = doc.id();
    set_camera(id, (-50.0, -40.0), 2.0, (800.0, 600.0));
    let t = uptime();
    push(
        id,
        &[
            sample(150.0, 160.0, t, Down),
            sample(350.0, 260.0, t + 0.1, Up),
        ],
    );
    block_on(doc.flush()).unwrap();

    let snapshot = load(save(&doc));
    let bounds = bounds_of(snapshot.stroke_components.values().next().unwrap());
    // surface = document * zoom - offset
    assert!(
        (bounds.0 - 50.0).abs() < 10.0 && (bounds.1 - 60.0).abs() < 10.0,
        "{bounds:?}"
    );
    assert!(
        (bounds.2 - 150.0).abs() < 10.0 && (bounds.3 - 110.0).abs() < 10.0,
        "{bounds:?}"
    );

    // A zoom change applies to later input at once, rendering follows.
    let camera_seq = set_camera(id, (0.0, 0.0), 1.0, (800.0, 600.0));
    wait_until("the camera", || {
        Frame::acquire(id, 0)
            .is_some_and(|f| f.view().host_camera_seq == camera_seq && f.view().camera.zoom == 1.0)
    });
}

fn tap(doc: u64, x: f64, y: f64) {
    let t = uptime();
    push(doc, &[sample(x, y, t, Down)]);
    push(doc, &[sample(x, y, t + 0.01, Up)]);
}

#[test]
fn pen_and_text_commands_run_in_order() {
    let _serial = serial();
    let (doc, events) = new_document();
    let id = doc.id();
    set_camera(id, (0.0, 0.0), 1.0, (800.0, 600.0));
    let mut expected = Vec::new();
    for i in 0..8 {
        let y = 40.0 + f64::from(i) * 60.0;
        doc.set_pen_style(PenStyle::Typewriter);
        tap(id, 100.0, y);
        // Typed in pieces, with a key in between.
        doc.text(format!("ab{i}"));
        doc.key(EditKey::Backspace, KeyModifiers::default());
        doc.text("c".into());
        expected.push("abc".to_string());
        // A tap elsewhere finishes the text box, then a stroke with the brush.
        tap(id, 500.0, y);
        doc.set_pen_style(PenStyle::Brush);
        draw_stroke(id, (300.0, y));
    }
    let state = block_on(doc.flush()).unwrap();
    assert_eq!(state.pen_style, PenStyle::Brush);
    assert!(!state.handling_text_input);

    let snapshot = load(save(&doc));
    let mut texts = Vec::new();
    let mut brush = 0;
    for stroke in snapshot.stroke_components.values() {
        match &**stroke {
            Stroke::TextStroke(t) => texts.push(t.text.clone()),
            Stroke::BrushStroke(_) => brush += 1,
            _ => {}
        }
    }
    assert_eq!(texts, expected);
    assert_eq!(brush, 8);
    assert!(events.errors.lock().unwrap().is_empty());
}

#[test]
fn undo_selection_clipboard_import_export() {
    let _serial = serial();
    let (doc, _) = new_document();
    let id = doc.id();
    draw_stroke(id, (100.0, 100.0));
    draw_stroke(id, (100.0, 200.0));
    assert!(block_on(doc.flush()).unwrap().can_undo);
    doc.undo();
    let state = block_on(doc.flush()).unwrap();
    assert!(state.can_redo);
    assert_eq!(stroke_count(save(&doc)), 1);
    doc.redo();
    assert_eq!(stroke_count(save(&doc)), 2);

    doc.select_all();
    assert!(block_on(doc.flush()).unwrap().has_selection);
    let items = block_on(doc.copy()).unwrap();
    assert!(!items.is_empty());
    block_on(doc.paste(items, None)).unwrap();
    assert_eq!(stroke_count(save(&doc)), 4);
    let cut = block_on(doc.cut()).unwrap();
    assert!(!cut.is_empty());
    assert_eq!(stroke_count(save(&doc)), 2);

    let svg = br#"<svg xmlns="http://www.w3.org/2000/svg" width="40" height="30"><rect width="40" height="30" fill="red"/></svg>"#;
    block_on(doc.import(svg.to_vec(), ImportKind::Svg, ImportOptions::default())).unwrap();
    assert_eq!(stroke_count(save(&doc)), 3);

    let pdf = block_on(doc.export(mnote_ffi::ExportSpec::Document {
        title: "t".into(),
        prefs_json: None,
    }))
    .unwrap();
    assert!(pdf[0].starts_with(b"%PDF"));
    let pages = block_on(doc.export(mnote_ffi::ExportSpec::Pages { prefs_json: None })).unwrap();
    assert!(!pages.is_empty());
    // Exported PDF back in.
    block_on(doc.import(pdf[0].clone(), ImportKind::Pdf, ImportOptions::default())).unwrap();
    assert!(stroke_count(save(&doc)) > 3);

    let png = block_on(doc.thumbnail(256, None)).unwrap();
    assert!(png.starts_with(b"\x89PNG"));
    assert!(!block_on(doc.page_bounds()).unwrap().is_empty());
    let png = block_on(doc.thumbnail(128, Some(0))).unwrap();
    assert!(png.starts_with(b"\x89PNG"));
    assert!(block_on(doc.thumbnail(128, Some(999))).is_err());

    // Bad input is an error, not a crash.
    assert!(matches!(
        doc.set_pens_config_json("{]".into()),
        Err(MnoteError::InvalidInput { .. })
    ));
    let pens = block_on(doc.pens_config_json()).unwrap();
    doc.set_pens_config_json(pens).unwrap();
    let config = block_on(doc.document_config_json()).unwrap();
    doc.set_document_config_json(config).unwrap();
    let engine = block_on(doc.engine_config_json()).unwrap();
    doc.set_engine_config_json(engine).unwrap();
    doc.set_pen_style(PenStyle::Typewriter);
    doc.insert_text("hello".into(), None);
    doc.select_word();
    doc.toggle_text_attribute(TextAttr::Underline { on: true });
    block_on(doc.flush()).unwrap();

    assert!(
        block_on(doc.import(vec![1, 2, 3], ImportKind::Pdf, ImportOptions::default())).is_err()
    );
    assert!(
        block_on(mnote_ffi::EngineCore::new().open(
            vec![1, 2, 3, 4, 5],
            mnote_ffi::FileKind::Rnote,
            None,
            None,
            false,
        ))
        .is_err()
    );
}

#[test]
fn frames_outlive_their_document() {
    let _serial = serial();
    let (doc, _) = new_document();
    let id = doc.id();
    let seq = draw_stroke(id, (100.0, 100.0));
    let frame = settled_frame(id, seq);
    // A selection puts an overlay into the next one.
    doc.select_all();
    let seq = block_on(doc.flush()).unwrap().applied_command;
    wait_until("an overlay", || {
        Frame::acquire(id, 0).is_some_and(|f| f.view().item_count > 0)
    });
    let overlay = settled_frame(id, seq);
    let sums = (frame.checksum(), overlay.checksum());
    assert!(Frame::acquire(id, u64::MAX).is_none(), "unchanged");

    doc.close();
    assert!(Frame::acquire(id, 0).is_none());
    assert_eq!(push(id, &[sample(0.0, 0.0, uptime(), Down)]), 0);
    assert!(matches!(block_on(doc.flush()), Err(MnoteError::Closed)));
    drop(doc);
    assert_eq!(sums, (frame.checksum(), overlay.checksum()));
}

#[test]
fn a_panic_poisons_one_document_only() {
    let _serial = serial();
    let (broken, events) = new_document();
    let (healthy, _) = new_document();
    draw_stroke(broken.id(), (100.0, 100.0));
    let frame = settled_frame(
        broken.id(),
        block_on(broken.flush()).unwrap().applied_command,
    );

    assert!(broken.debug_panic() > 0);
    wait_until("the report", || !events.poisoned.lock().unwrap().is_empty());
    assert_eq!(events.poisoned.lock().unwrap()[0], "mnote test hook panic");

    assert_eq!(push(broken.id(), &[sample(0.0, 0.0, uptime(), Down)]), 0);
    assert_eq!(broken.undo(), 0);
    assert!(matches!(
        block_on(broken.save("x".into())),
        Err(MnoteError::Poisoned { .. })
    ));
    assert!(matches!(
        broken.ui_state(),
        Err(MnoteError::Poisoned { .. })
    ));
    assert!(frame.checksum() > 0);
    broken.close();

    draw_stroke(healthy.id(), (100.0, 100.0));
    assert_eq!(stroke_count(save(&healthy)), 1);
}

fn cycle(file: &[u8]) {
    let (doc, _) = open(file.to_vec());
    let seq = draw_stroke(doc.id(), (100.0, 100.0));
    settled_frame(doc.id(), seq);
    save(&doc);
    doc.close();
}

#[test]
fn a_hundred_documents_leave_nothing_behind() {
    let _serial = serial();
    let file = test_file("v0-15-0-test.rnote");
    // Warm up pools, caches and fonts.
    for _ in 0..20 {
        cycle(&file);
    }
    std::thread::sleep(std::time::Duration::from_millis(1500));
    let (threads, live) = (thread_count(), LIVE.load(Ordering::Relaxed));
    for _ in 0..100 {
        cycle(&file);
    }
    std::thread::sleep(std::time::Duration::from_millis(1500));
    let (threads_after, live_after) = (thread_count(), LIVE.load(Ordering::Relaxed));
    println!(
        "100 cycles: threads {threads} -> {threads_after}, live Rust bytes {live} -> {live_after} ({:+})",
        live_after - live
    );
    assert!(threads_after <= threads + 1, "leaked threads");
    // The document is ~0.5 MB: one leaked per cycle would be tens of megabytes.
    assert!(live_after - live < 1 << 20, "leaked memory");
}

#[test]
fn four_documents_at_once() {
    let _serial = serial();
    let workers: Vec<_> = (0..4)
        .map(|n| {
            std::thread::spawn(move || {
                let (doc, events) = open(test_file(FILES[n + 2]));
                let before = stroke_count(test_file(FILES[n + 2]));
                for i in 0..10 {
                    draw_stroke(doc.id(), (100.0, 80.0 + f64::from(i) * 30.0));
                }
                let seq = block_on(doc.flush()).unwrap().applied_command;
                assert!(settled_frame(doc.id(), seq).checksum() > 0);
                assert_eq!(stroke_count(save(&doc)), before + 10);
                assert!(events.errors.lock().unwrap().is_empty());
            })
        })
        .collect();
    for worker in workers {
        worker.join().unwrap();
    }
}

/// The first overlay group of a frame: id, transform, content address and item count.
fn group_of(frame: &Frame) -> Option<(u64, [f64; 6], usize, usize)> {
    let v = frame.view();
    if v.group_count == 0 {
        return None;
    }
    // SAFETY: a live frame with at least one group.
    unsafe {
        let group = &*v.groups;
        let content = &*group.content;
        let items = std::slice::from_raw_parts(v.items, v.item_count);
        assert!(
            items
                .iter()
                .any(|i| i.kind == MnoteOverlayKind::Group as u32 && i.group == 0)
        );
        for i in 0..content.item_count {
            let item = &*content.items.add(i);
            assert!(item.path_start + item.path_len <= content.path_count);
        }
        Some((
            group.id,
            group.transform,
            group.content as usize,
            content.item_count,
        ))
    }
}

#[test]
fn a_dragged_selection_keeps_its_group() {
    let _serial = serial();
    let (doc, _) = new_document();
    let id = doc.id();
    set_camera(id, (0.0, 0.0), 1.0, (800.0, 600.0));
    draw_stroke(id, (100.0, 100.0));
    draw_stroke(id, (100.0, 200.0));
    doc.set_pen_style(PenStyle::Selector);
    let selected = doc.select_all();
    let flat = settled_frame(id, selected);
    assert!(group_of(&flat).is_none(), "groups come only when asked for");
    let flat_items = flat.view().item_count;

    let on = doc.set_overlay_groups(true);
    let first = settled_frame(id, on);
    let (group, transform, content, items) = group_of(&first).expect("no group");
    assert!(items > 0 && first.view().item_count < flat_items);
    assert_eq!(transform, [1.0, 0.0, 0.0, 1.0, 0.0, 0.0]);

    // Drag the selection by (30, 20).
    let t = uptime();
    push(id, &[sample(160.0, 150.0, t, Down)]);
    let moved = push(id, &[sample(190.0, 170.0, t + 0.02, Move)]);
    let dragged = settled_frame(id, moved);
    let (same_group, transform, same_content, _) = group_of(&dragged).expect("no group");
    assert_eq!((same_group, same_content), (group, content));
    assert!(
        (transform[4] - 30.0).abs() < 1.0 && (transform[5] - 20.0).abs() < 1.0,
        "{transform:?}"
    );
    // A frame held by the host keeps its content after the group moved on.
    let released = push(id, &[sample(190.0, 170.0, t + 0.04, Up)]);
    doc.close();
    let _ = released;
    assert_eq!(group_of(&dragged).unwrap().3, items);
}

/// A stroke in progress of `n` samples, the pen still down.
fn pen_down(doc: u64, y: f64, n: usize) -> u64 {
    let t = uptime();
    let samples: Vec<_> = (0..n)
        .map(|i| {
            let phase = if i == 0 { Down } else { Move };
            sample(100.0 + (i % 400) as f64, y, t + i as f64 * 0.008, phase)
        })
        .collect();
    push(doc, &samples)
}

#[test]
fn discarded_input_leaves_no_trace_and_keeps_its_place_in_the_queue() {
    let _serial = serial();
    let (doc, _) = new_document();
    let id = doc.id();
    set_camera(id, (0.0, 0.0), 1.0, (800.0, 600.0));
    draw_stroke(id, (100.0, 100.0));
    let before = block_on(doc.flush()).unwrap();

    // More samples than one queued piece holds, all pushed before the discard. Nothing waits
    // in between, so the queue alone keeps the order.
    pen_down(id, 200.0, 10_000);
    let discarded = mnote_pen_discard(id);
    assert!(discarded > 0);
    draw_stroke(id, (100.0, 300.0));
    let after = block_on(doc.flush()).unwrap();
    assert!(after.content_revision > before.content_revision);
    assert_eq!(stroke_count(save(&doc)), 2);
    // One undo step for the second stroke, one for the first, none for the discarded one.
    doc.undo();
    assert_eq!(stroke_count(save(&doc)), 1);
    doc.undo();
    assert_eq!(stroke_count(save(&doc)), 0);
    assert!(!block_on(doc.flush()).unwrap().can_undo);

    // With no input in progress nothing happens.
    let idle = block_on(doc.flush()).unwrap().content_revision;
    mnote_pen_discard(id);
    assert_eq!(block_on(doc.flush()).unwrap().content_revision, idle);
    doc.close();
    assert_eq!(mnote_pen_discard(id), 0);
}

/// A discard from another thread must not land inside a push, however large.
#[test]
fn a_large_push_is_one_piece_in_the_queue() {
    use std::sync::atomic::{AtomicBool, Ordering};
    let _serial = serial();
    let (doc, _) = new_document();
    let id = doc.id();
    // Sixteen queue pieces. Hover samples this close in time cost the engine next to nothing.
    let t = uptime();
    let samples: Vec<_> = (0..16 * 4096)
        .map(|_| sample(10.0, 10.0, t, mnote_ffi::capi::MnotePenPhase::Hover))
        .collect();
    let done = AtomicBool::new(false);
    let (pushes, discards) = std::thread::scope(|scope| {
        let discarding = scope.spawn(|| {
            let mut seqs = Vec::new();
            while !done.load(Ordering::Relaxed) {
                seqs.push(mnote_pen_discard(id));
                std::thread::sleep(std::time::Duration::from_micros(20));
            }
            seqs
        });
        let pushes: Vec<u64> = (0..50).map(|_| push(id, &samples)).collect();
        done.store(true, Ordering::Relaxed);
        (pushes, discarding.join().unwrap())
    });
    for last in pushes {
        let inside = discards.iter().find(|&&seq| seq > last - 16 && seq < last);
        assert_eq!(inside, None, "inside the push ending at {last}");
    }
    block_on(doc.flush()).unwrap();
}
