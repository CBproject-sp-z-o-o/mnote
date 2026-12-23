//! `int32_t mnote_spike_render(const char *in_rnote, const char *out_dir)`
//! Loads a .rnote file and writes doc.svg, doc.pdf, page-NNN.png into `out_dir`.
//! Returns 0 on success, 1 on error, 2 on panic; the message goes to `out_dir/error.txt`.

use anyhow::Context;
use futures::executor::block_on;
use rnote_engine::Engine;
use rnote_engine::engine::EngineSnapshot;
use rnote_engine::engine::export::{
    DocExportFormat, DocExportPrefs, DocPagesExportFormat, DocPagesExportPrefs,
};
use std::ffi::{CStr, OsStr, c_char};
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::time::Instant;

fn render(input: &Path, out: &Path) -> anyhow::Result<()> {
    let start = Instant::now();
    let bytes = std::fs::read(input).with_context(|| format!("reading {input:?}"))?;
    let snapshot = block_on(EngineSnapshot::load_from_rnote_bytes(bytes))?;
    let mut engine = Engine::default();
    let _ = engine.load_snapshot(snapshot);
    eprintln!("loaded in {:?}", start.elapsed());

    for (format, name) in [
        (DocExportFormat::Svg, "doc.svg"),
        (DocExportFormat::Pdf, "doc.pdf"),
    ] {
        let prefs = DocExportPrefs {
            export_format: format,
            ..Default::default()
        };
        let data = block_on(engine.export_doc("spike".to_string(), Some(prefs)))??;
        std::fs::write(out.join(name), data)?;
        eprintln!("{name} at {:?}", start.elapsed());
    }

    let prefs = DocPagesExportPrefs {
        export_format: DocPagesExportFormat::Png,
        ..Default::default()
    };
    let pages = block_on(engine.export_doc_pages(Some(prefs)))??;
    for (i, png) in pages.iter().enumerate() {
        std::fs::write(out.join(format!("page-{i:03}.png")), png)?;
    }
    eprintln!("{} PNG page(s) at {:?}", pages.len(), start.elapsed());
    Ok(())
}

/// # Safety
/// Both arguments must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mnote_spike_render(
    in_rnote: *const c_char,
    out_dir: *const c_char,
) -> i32 {
    // SAFETY: guaranteed by the caller.
    let path =
        |p: *const c_char| Path::new(OsStr::from_bytes(unsafe { CStr::from_ptr(p) }.to_bytes()));
    let (input, out) = (path(in_rnote), path(out_dir));
    let (code, message) = match std::panic::catch_unwind(|| render(input, out)) {
        Ok(Ok(())) => return 0,
        Ok(Err(e)) => (1, format!("{e:?}")),
        Err(panic) => (2, format!("panic: {:?}", panic.downcast_ref::<String>())),
    };
    eprintln!("mnote_spike_render: {message}");
    let _ = std::fs::write(out.join("error.txt"), message);
    code
}
