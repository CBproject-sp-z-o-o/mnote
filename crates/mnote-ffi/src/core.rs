//! The UniFFI objects.

// Imports
use crate::session::{self, DocShared, MAX_COORDINATE, Session, Setup, doc_rect};
use crate::types::*;
use crate::{guard, memory};
use anyhow::Context;
use p2d::math::Vector2;
use rnote_compose::ext::SPLIT_ALIGNED_MAX;
use rnote_compose::{PenEvent, SplitOrder};
use rnote_engine::Engine;
use rnote_engine::Image;
use rnote_engine::document::DocumentConfig;
use rnote_engine::engine::export::{DocExportPrefs, DocPagesExportPrefs, SelectionExportPrefs};
use rnote_engine::engine::import::PdfImportPageSpacing;
use rnote_engine::engine::{EngineConfig, EngineSnapshot, StrokeContent};
use rnote_engine::pens::{PenStyle as EnginePenStyle, PensConfig};
use rnote_engine::strokes::resize::{ImageSizeOption, Resize};
use rnote_engine::strokes::{Stroke, VectorImage};
use serde::{Deserialize, Serialize};
use std::future::Future;
use std::io::Read;
use std::sync::Arc;
use std::time::Instant;

/// Called on the document's engine thread: return quickly, and hop elsewhere before calling
/// back into the document.
#[uniffi::export(with_foreign)]
pub trait DocumentDelegate: Send + Sync {
    /// A new frame can be acquired. Not repeated until it was.
    fn frame_ready(&self);
    fn state_changed(&self, change: StateChange, state: UiState);
    fn error(&self, message: String);
    /// The engine crashed. Reopen the document from the last saved bytes.
    fn poisoned(&self, message: String);
}

fn failed(e: impl std::fmt::Display) -> MnoteError {
    MnoteError::Failed {
        message: format!("{e:#}"),
    }
}

fn load_error(e: impl std::fmt::Display) -> MnoteError {
    MnoteError::Load {
        message: format!("{e:#}"),
    }
}

fn parse<T: serde::de::DeserializeOwned>(json: &str) -> Result<T, MnoteError> {
    serde_json::from_str(json).map_err(|e| MnoteError::InvalidInput {
        message: e.to_string(),
    })
}

fn to_json(value: &impl Serialize) -> Result<String, MnoteError> {
    serde_json::to_string(value).map_err(failed)
}

/// Wait for a worker of the engine.
async fn worker<T>(
    rx: impl Future<Output = Result<anyhow::Result<T>, futures::channel::oneshot::Canceled>>,
) -> Result<T, MnoteError> {
    rx.await
        .context("the background task failed")
        .and_then(|r| r)
        .map_err(failed)
}

/// Run on a rayon worker.
async fn on_worker<T: Send + 'static>(
    f: impl FnOnce() -> anyhow::Result<T> + Send + 'static,
) -> Result<T, MnoteError> {
    let (tx, rx) = futures::channel::oneshot::channel();
    rayon::spawn(move || {
        let _ = tx.send(f());
    });
    worker(rx).await
}

/// The version of the engine which wrote these `.rnote` bytes.
#[uniffi::export]
pub fn source_format_version(data: Vec<u8>) -> Result<String, MnoteError> {
    header_version(&data).map_err(load_error)
}

/// rnote writes the version first, so usually only the start needs to be decompressed.
fn header_version(data: &[u8]) -> anyhow::Result<String> {
    #[derive(Deserialize)]
    struct Header {
        version: String,
    }
    let mut start = Vec::new();
    flate2::read::MultiGzDecoder::new(data)
        .take(128)
        .read_to_end(&mut start)?;
    if let Some(version) = std::str::from_utf8(&start)
        .unwrap_or_default()
        .strip_prefix("{\"version\":\"")
        .and_then(|rest| rest.split_once('"'))
    {
        return Ok(version.0.to_string());
    }
    let decoder = flate2::read::MultiGzDecoder::new(data);
    Ok(serde_json::from_reader::<_, Header>(std::io::BufReader::new(decoder))?.version)
}

#[derive(Debug, Default, Serialize, Deserialize)]
#[serde(default)]
struct Config {
    document: DocumentConfig,
    engine: EngineConfig,
}

fn parse_config(json: Option<String>) -> Result<Config, MnoteError> {
    json.map_or_else(|| Ok(Config::default()), |json| parse(&json))
}

/// Makes documents.
#[derive(Debug, Default, uniffi::Object)]
pub struct EngineCore {}

#[uniffi::export]
impl EngineCore {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        // Make one early, so that the first stroke of the process is not slow.
        session::prewarm();
        Arc::default()
    }

    /// `{"document": DocumentConfig, "engine": EngineConfig}`, the defaults.
    pub fn default_config_json(&self) -> String {
        to_json(&Config::default()).unwrap_or_default()
    }

    /// An empty document. `config_json` has the shape of [EngineCore::default_config_json], all parts optional.
    #[uniffi::method(default(config_json = None, delegate = None))]
    pub fn new_document(
        &self,
        config_json: Option<String>,
        delegate: Option<Arc<dyn DocumentDelegate>>,
    ) -> Result<Arc<DocumentHandle>, MnoteError> {
        let config = parse_config(config_json)?;
        let shared = session::spawn(Setup {
            engine: config.engine,
            document: config.document,
            snapshot: None,
            delegate,
        })?;
        Ok(Arc::new(DocumentHandle {
            shared,
            source_version: None,
            repaired_numbers: 0,
        }))
    }

    /// The memory which opening a document may take before `open` asks with `TooLarge`.
    pub fn large_document_bytes(&self) -> u64 {
        memory::large_document_bytes()
    }

    /// Open a file. Only the `engine` part of `config_json` applies, the rest comes from the file.
    ///
    /// A large document fails with `TooLarge` unless `allow_large` is set. No size is refused
    /// outright, so whatever was saved can be opened again.
    #[uniffi::method(default(config_json = None, delegate = None, allow_large = false))]
    pub async fn open(
        &self,
        data: Vec<u8>,
        kind: FileKind,
        config_json: Option<String>,
        delegate: Option<Arc<dyn DocumentDelegate>>,
        allow_large: bool,
    ) -> Result<Arc<DocumentHandle>, MnoteError> {
        let config = parse_config(config_json)?;
        let (data, decompressed_bytes) = on_worker(move || {
            let size = match kind {
                FileKind::Rnote => guard::check_rnote(&data)?,
                FileKind::Xopp => guard::check_xopp(&data)?,
            };
            Ok((data, size))
        })
        .await
        .map_err(|e| match e {
            MnoteError::Failed { message } => MnoteError::Load { message },
            other => other,
        })?;
        if !allow_large {
            let budget = memory::large_document_bytes();
            // Files of the current version are read in pieces, about their decompressed size is
            // needed. The others are held whole, as text and as the tree parsed from it.
            let whole = match kind {
                FileKind::Xopp => true,
                FileKind::Rnote => {
                    decompressed_bytes.saturating_mul(3) > budget
                        && !header_version(&data).is_ok_and(|v| v.starts_with("0.15."))
                }
            };
            let needed_bytes = decompressed_bytes.saturating_mul(if whole { 3 } else { 1 });
            if needed_bytes > budget {
                return Err(MnoteError::TooLarge {
                    decompressed_bytes,
                    needed_bytes,
                });
            }
        }
        let (snapshot, source_version) = match kind {
            FileKind::Rnote => {
                let version = header_version(&data).map_err(load_error)?;
                let snapshot = EngineSnapshot::load_from_rnote_bytes(data)
                    .await
                    .map_err(load_error)?;
                (snapshot, Some(version))
            }
            FileKind::Xopp => {
                let prefs = config.engine.import_prefs.xopp_import_prefs;
                let snapshot = EngineSnapshot::load_from_xopp_bytes(data, prefs)
                    .await
                    .map_err(load_error)?;
                (snapshot, None)
            }
        };
        let repaired_numbers = snapshot.repaired_numbers as u64;
        let shared = session::spawn(Setup {
            engine: config.engine,
            document: config.document,
            snapshot: Some(snapshot),
            delegate,
        })?;
        Ok(Arc::new(DocumentHandle {
            shared,
            source_version,
            repaired_numbers,
        }))
    }
}

/// One open document.
///
/// Calls returning `u64` post a command and return at once: commands, pen samples and ticks of
/// a document run in the order they were posted. The result shows up in a `UiState` whose
/// `applied_command` is at least the returned number. 0 means the document cannot take commands.
/// The `async` calls run after everything posted before them.
#[derive(Debug, uniffi::Object)]
pub struct DocumentHandle {
    shared: Arc<DocShared>,
    source_version: Option<String>,
    repaired_numbers: u64,
}

impl Drop for DocumentHandle {
    fn drop(&mut self) {
        // Releasing must not block, it can happen on the main thread.
        self.shared.close(false);
    }
}

impl DocumentHandle {
    fn post(&self, job: impl FnOnce(&mut Session) + Send + 'static) -> u64 {
        self.shared.post(job)
    }

    async fn query<T: Send + 'static>(
        &self,
        job: impl FnOnce(&mut Session) -> T + Send + 'static,
    ) -> Result<T, MnoteError> {
        self.shared.query(job).await
    }

    /// Insert generated strokes, after everything drawn while they were being made.
    async fn insert_generated(
        &self,
        strokes: Vec<(
            Stroke,
            Option<rnote_engine::store::chrono_comp::StrokeLayer>,
        )>,
        adjust_document: bool,
    ) -> Result<(), MnoteError> {
        self.query(move |s| {
            let flags = s.engine.import_generated_content(strokes, adjust_document);
            s.apply(flags);
        })
        .await
    }
}

/// Page exports stop at this many pages, say so rather than leaving some out.
fn all_pages(engine: &Engine) -> Result<(), MnoteError> {
    if engine.pages_bounds_w_content(SplitOrder::default()).len() >= SPLIT_ALIGNED_MAX {
        return Err(MnoteError::Failed {
            message: format!(
                "the document has more than {SPLIT_ALIGNED_MAX} pages, export a selection"
            ),
        });
    }
    Ok(())
}

fn point(p: DocPoint) -> Vector2 {
    let bounded = |v: f64| {
        if v.is_nan() {
            0.0
        } else {
            v.clamp(-MAX_COORDINATE, MAX_COORDINATE)
        }
    };
    Vector2::new(bounded(p.x), bounded(p.y))
}

/// Where content goes if the host names no position.
fn import_position(s: &Session, position: Option<DocPoint>) -> Vector2 {
    position.map_or_else(
        || s.engine.camera.viewport().mins + Stroke::IMPORT_OFFSET_DEFAULT,
        point,
    )
}

fn paste_text(s: &mut Session, text: String, position: Option<DocPoint>) {
    let flags = if s.engine.penholder.is_handling_text_input() {
        s.engine
            .handle_pen_event(PenEvent::Text { text }, None, Instant::now())
            .1
    } else {
        let pos = import_position(s, position);
        s.engine.insert_text(text, Some(pos))
    };
    s.apply(flags);
}

fn paste_stroke_content(s: &mut Session, content: StrokeContent, position: Option<DocPoint>) {
    if content.strokes.is_empty() || content.size().is_none() {
        return;
    }
    let format = &s.engine.document.config.format;
    let resize = ImageSizeOption::ResizeImage(Resize {
        width: format.width(),
        height: format.height(),
        layout_fixed_width: s.engine.document.config.layout.is_fixed_width(),
        max_viewpoint: None,
        restrain_to_viewport: false,
        respect_borders: false,
    });
    let pos = import_position(s, position);
    let flags = s.engine.insert_stroke_content(content, pos, resize);
    s.apply(flags);
}

/// Only in builds for testing, so that a host can test its recovery from a crash.
#[cfg(feature = "test-hooks")]
#[uniffi::export]
impl DocumentHandle {
    /// Panics on the engine thread, which poisons the document.
    pub fn debug_panic(&self) -> u64 {
        self.shared.post(|_| panic!("mnote test hook panic"))
    }
}

#[uniffi::export]
impl DocumentHandle {
    /// The id used by the C interface.
    pub fn id(&self) -> u64 {
        self.shared.id
    }

    /// Stops the engine thread and waits for it. Later calls fail. Also happens on release.
    pub fn close(&self) {
        self.shared.close(true);
    }

    /// Wait until everything posted before is processed.
    pub async fn flush(&self) -> Result<UiState, MnoteError> {
        let shared = Arc::clone(&self.shared);
        self.query(move |s| {
            s.publish_state();
            shared.ui_state()
        })
        .await?
    }

    /// The last published state, without waiting.
    pub fn ui_state(&self) -> Result<UiState, MnoteError> {
        self.shared.ui_state()
    }

    /// For opened `.rnote` files the version which wrote them, else none.
    pub fn source_format_version(&self) -> Option<String> {
        self.source_version.clone()
    }

    /// How many numbers of the opened file were unreadable and replaced. Above 0 the user should
    /// be told to check the document.
    pub fn repaired_numbers(&self) -> u64 {
        self.repaired_numbers
    }

    /// Have frames describe overlay groups, such as the highlight of a selection, instead of
    /// listing their items one by one. Turn this on in a host which draws `MnoteOverlayKind_Group`.
    pub fn set_overlay_groups(&self, enabled: bool) -> u64 {
        self.post(move |s| {
            s.groups = enabled.then(Vec::new);
            s.dirty = true;
        })
    }

    /// Inactive documents drop their rendering and publish no frames.
    pub fn set_active(&self, active: bool) -> u64 {
        self.post(move |s| s.set_active(active))
    }

    // Saving, export, import. These only snapshot on the engine thread.

    pub async fn save(&self, file_name: String) -> Result<SaveResult, MnoteError> {
        let (rx, content_revision) = self
            .query(move |s| (s.engine.save_as_rnote_bytes(file_name), s.content_revision))
            .await?;
        Ok(SaveResult {
            data: worker(rx).await?,
            content_revision,
        })
    }

    /// One entry per exported file.
    pub async fn export(&self, spec: ExportSpec) -> Result<Vec<Vec<u8>>, MnoteError> {
        match spec {
            ExportSpec::Document { title, prefs_json } => {
                let prefs: Option<DocExportPrefs> = prefs_json.as_deref().map(parse).transpose()?;
                let rx = self
                    .query(move |s| {
                        all_pages(&s.engine).map(|()| s.engine.export_doc(title, prefs))
                    })
                    .await??;
                Ok(vec![worker(rx).await?])
            }
            ExportSpec::Pages { prefs_json } => {
                let prefs: Option<DocPagesExportPrefs> =
                    prefs_json.as_deref().map(parse).transpose()?;
                let rx = self
                    .query(move |s| all_pages(&s.engine).map(|()| s.engine.export_doc_pages(prefs)))
                    .await??;
                worker(rx).await
            }
            ExportSpec::Selection { prefs_json } => {
                let prefs: Option<SelectionExportPrefs> =
                    prefs_json.as_deref().map(parse).transpose()?;
                let rx = self
                    .query(move |s| s.engine.export_selection(prefs))
                    .await?;
                Ok(worker(rx).await?.into_iter().collect())
            }
        }
    }

    /// Insert content, using the import prefs of the engine config.
    pub async fn import(
        &self,
        data: Vec<u8>,
        kind: ImportKind,
        options: ImportOptions,
    ) -> Result<(), MnoteError> {
        let position = options.position;
        match kind {
            ImportKind::Svg => {
                guard::check_svg(&data).map_err(failed)?;
                let rx = self
                    .query(move |s| {
                        let pos = import_position(s, position);
                        s.engine.generate_vectorimage_from_bytes(pos, data, false)
                    })
                    .await?;
                let image: VectorImage = worker(rx).await?;
                self.insert_generated(vec![(Stroke::VectorImage(image), None)], false)
                    .await
            }
            ImportKind::Bitmap => {
                let rx = self
                    .query(move |s| {
                        let pos = import_position(s, position);
                        s.engine.generate_bitmapimage_from_bytes(pos, data, false)
                    })
                    .await?;
                let image = worker(rx).await?;
                self.insert_generated(vec![(Stroke::BitmapImage(image), None)], false)
                    .await
            }
            ImportKind::Pdf => {
                let range = match (options.first_page, options.page_count) {
                    (None, None) => None,
                    (first, count) => {
                        let first = first.unwrap_or(0) as usize;
                        Some(first..first.saturating_add(count.map_or(usize::MAX, |c| c as usize)))
                    }
                };
                let password = options.password;
                let (rx, adjust_document) = self
                    .query(move |s| {
                        let prefs = s.config.read().import_prefs.pdf_import_prefs;
                        let pos = match (position, prefs.page_spacing) {
                            (Some(p), _) => point(p),
                            // Page by page starts at the left edge of the document.
                            (None, PdfImportPageSpacing::OnePerDocumentPage) => {
                                Vector2::new(0.0, s.engine.camera.viewport().mins[1].max(0.0))
                            }
                            (None, PdfImportPageSpacing::Continuous) => import_position(s, None),
                        };
                        (
                            s.engine
                                .generate_pdf_pages_from_bytes(data, pos, range, password),
                            prefs.adjust_document,
                        )
                    })
                    .await?;
                let strokes = worker(rx).await?;
                self.insert_generated(strokes, adjust_document).await
            }
            ImportKind::PlainText => {
                let text = String::from_utf8(data).map_err(failed)?;
                self.query(move |s| paste_text(s, text, position)).await
            }
            ImportKind::StrokeContent => {
                guard::check_stroke_content(&data).map_err(failed)?;
                let content: StrokeContent = serde_json::from_slice(&data).map_err(failed)?;
                self.query(move |s| paste_stroke_content(s, content, position))
                    .await
            }
        }
    }

    /// A PNG fitting into `max_px` squared: of the content, or of page `page` (see `page_bounds`).
    pub async fn thumbnail(&self, max_px: u32, page: Option<u32>) -> Result<Vec<u8>, MnoteError> {
        let max_px = max_px.clamp(1, 4096);
        let Some(page) = page else {
            let rx = self
                .query(move |s| {
                    s.engine.generate_thumbnail(
                        max_px,
                        rnote_engine::engine::export::SelectionExportFormat::Png,
                    )
                })
                .await?;
            return worker(rx).await?.ok_or_else(|| failed("nothing to draw"));
        };
        let content = self
            .query(move |s| {
                s.engine
                    .extract_pages_content(SplitOrder::default())
                    .into_iter()
                    .nth(page as usize)
            })
            .await?
            .ok_or_else(|| MnoteError::InvalidInput {
                message: format!("there is no page {page}"),
            })?;
        on_worker(move || {
            let svg = content
                .gen_svg(true, true, false, 0.0)?
                .context("the page has no bounds")?;
            let extents = svg.bounds.extents();
            let scale = f64::from(max_px) / extents[0].max(extents[1]).max(1.0);
            let image: Image = svg.gen_image(scale)?;
            image.into_encoded_bytes(::image::ImageFormat::Png, None)
        })
        .await
    }

    /// Pages with content, in document coordinates.
    pub async fn page_bounds(&self) -> Result<Vec<DocRect>, MnoteError> {
        self.query(|s| {
            s.engine
                .pages_bounds_w_content(SplitOrder::default())
                .into_iter()
                .map(doc_rect)
                .collect()
        })
        .await
    }

    // History

    pub fn undo(&self) -> u64 {
        self.post(|s| {
            let flags = s.engine.undo(Instant::now());
            s.apply(flags);
        })
    }

    pub fn redo(&self) -> u64 {
        self.post(|s| {
            let flags = s.engine.redo(Instant::now());
            s.apply(flags);
        })
    }

    // Pens

    pub fn set_pen_style(&self, style: PenStyle) -> u64 {
        self.post(move |s| {
            let flags = s.engine.change_pen_style(EnginePenStyle::from(style));
            s.apply(flags);
        })
    }

    /// A temporary style, dropped after the next finished pen action.
    pub fn set_pen_style_override(&self, style: Option<PenStyle>) -> u64 {
        self.post(move |s| {
            let flags = s.engine.change_pen_style_override(style.map(Into::into));
            s.apply(flags);
        })
    }

    pub fn set_pen_mode(&self, mode: PenMode) -> u64 {
        self.post(move |s| {
            let flags = s.engine.change_pen_mode(mode.into());
            s.apply(flags);
        })
    }

    pub fn shortcut(&self, key: ShortcutKey) -> u64 {
        self.post(move |s| {
            let (_, flags) = s
                .engine
                .handle_pressed_shortcut_key(key.into(), Instant::now());
            s.apply(flags);
        })
    }

    // Keyboard and text

    pub fn key(&self, key: EditKey, modifiers: KeyModifiers) -> u64 {
        self.post(move |s| {
            let event = PenEvent::KeyPressed {
                keyboard_key: key.into(),
                modifier_keys: modifiers.to_engine(),
            };
            let (_, flags) = s.engine.handle_pen_event(event, None, Instant::now());
            s.apply(flags);
        })
    }

    /// Committed text from the keyboard or input method, for the typewriter.
    pub fn text(&self, text: String) -> u64 {
        self.post(move |s| {
            let (_, flags) =
                s.engine
                    .handle_pen_event(PenEvent::Text { text }, None, Instant::now());
            s.apply(flags);
        })
    }

    /// Start a new text box (switches to the typewriter).
    pub fn insert_text(&self, text: String, position: Option<DocPoint>) -> u64 {
        self.post(move |s| {
            let pos = import_position(s, position);
            let flags = s.engine.insert_text(text, Some(pos));
            s.apply(flags);
        })
    }

    /// Toggle the attribute on the selected text.
    pub fn toggle_text_attribute(&self, attribute: TextAttr) -> u64 {
        self.post(move |s| {
            let flags = s.engine.text_selection_toggle_attribute(attribute.into());
            s.apply(flags);
        })
    }

    /// Set the attribute on the selected text.
    pub fn add_text_attribute(&self, attribute: TextAttr) -> u64 {
        self.post(move |s| {
            let flags = s.engine.text_selection_add_attribute(attribute.into());
            s.apply(flags);
        })
    }

    pub fn remove_text_attributes(&self) -> u64 {
        self.post(|s| {
            let flags = s.engine.text_selection_remove_attributes();
            s.apply(flags);
        })
    }

    /// Color of the selected text, or of the whole text box.
    pub fn set_text_color(&self, color: RgbaColor) -> u64 {
        self.post(move |s| {
            let flags = s.engine.text_change_color(color.into());
            s.apply(flags);
        })
    }

    pub fn select_word(&self) -> u64 {
        self.post(|s| {
            s.engine.text_select_closest_word();
            let flags = s.engine.current_pen_update_state();
            s.apply(flags);
        })
    }

    pub fn select_line(&self) -> u64 {
        self.post(|s| {
            s.engine.text_select_closest_line();
            let flags = s.engine.current_pen_update_state();
            s.apply(flags);
        })
    }

    // Configuration, as the engine's JSON

    pub async fn pens_config_json(&self) -> Result<String, MnoteError> {
        self.query(|s| to_json(&s.config.read().pens_config))
            .await?
    }

    pub fn set_pens_config_json(&self, json: String) -> Result<u64, MnoteError> {
        let pens: PensConfig = parse(&json)?;
        Ok(self.post(move |s| {
            s.config.write().pens_config = pens;
            let flags = s.engine.reinstall_pen_current_style();
            s.apply(flags);
        }))
    }

    pub async fn engine_config_json(&self) -> Result<String, MnoteError> {
        self.query(|s| to_json(&*s.config.read())).await?
    }

    pub fn set_engine_config_json(&self, json: String) -> Result<u64, MnoteError> {
        let config: EngineConfig = parse(&json)?;
        Ok(self.post(move |s| {
            s.config.load_values(config);
            let flags = s.engine.reinstall_pen_current_style();
            s.apply(flags);
        }))
    }

    pub async fn document_config_json(&self) -> Result<String, MnoteError> {
        self.query(|s| to_json(&s.engine.document.config)).await?
    }

    pub fn set_document_config_json(&self, json: String) -> Result<u64, MnoteError> {
        let config: DocumentConfig = parse(&json)?;
        Ok(self.post(move |s| {
            s.engine.document.config = config;
            let mut flags =
                s.engine.doc_resize_to_fit_content() | s.engine.background_rendering_regenerate();
            flags.store_modified = true;
            flags.refresh_ui = true;
            s.apply(flags);
        }))
    }

    pub fn set_layout(&self, layout: DocLayout) -> u64 {
        self.post(move |s| {
            let mut flags = s.engine.set_doc_layout(layout.into());
            flags.store_modified = true;
            flags.refresh_ui = true;
            s.apply(flags);
        })
    }

    // Pages, in the fixed size layout

    pub fn add_page(&self) -> u64 {
        self.post(|s| {
            let flags = s.engine.doc_add_page_fixed_size();
            s.apply(flags);
        })
    }

    pub fn remove_page(&self) -> u64 {
        self.post(|s| {
            let mut flags = s.engine.doc_remove_page_fixed_size();
            flags.store_modified |= flags.resize;
            s.apply(flags);
        })
    }

    /// Scroll to the origin, fitting a page into `viewport_width` if given.
    pub fn return_to_origin(&self, viewport_width: Option<f64>) -> u64 {
        self.post(move |s| {
            let flags = s.engine.return_to_origin(viewport_width);
            s.apply(flags);
        })
    }

    // Selection and clipboard

    pub fn select_all(&self) -> u64 {
        self.post(|s| {
            let flags = s.engine.select_all_strokes();
            s.apply(flags);
        })
    }

    pub fn deselect_all(&self) -> u64 {
        self.post(|s| {
            let flags = s.engine.deselect_all_strokes();
            s.apply(flags);
        })
    }

    pub fn duplicate_selection(&self) -> u64 {
        self.post(|s| {
            let mut flags = s.engine.duplicate_selection();
            flags.store_modified = true;
            s.apply(flags);
        })
    }

    pub fn delete_selection(&self) -> u64 {
        self.post(|s| {
            let mut flags = s.engine.trash_selection();
            flags.store_modified = true;
            s.apply(flags);
        })
    }

    pub fn invert_selection_colors(&self) -> u64 {
        self.post(|s| {
            let flags = s.engine.invert_selection_colors();
            s.apply(flags);
        })
    }

    pub fn set_selection_stroke_color(&self, color: RgbaColor) -> u64 {
        self.post(move |s| {
            let flags = s.engine.change_selection_stroke_colors(color.into());
            s.apply(flags);
        })
    }

    pub fn set_selection_fill_color(&self, color: RgbaColor) -> u64 {
        self.post(move |s| {
            let flags = s.engine.change_selection_fill_colors(color.into());
            s.apply(flags);
        })
    }

    /// Delete all strokes.
    pub fn clear(&self) -> u64 {
        self.post(|s| {
            let mut flags = s.engine.clear();
            flags.store_modified = true;
            s.apply(flags);
        })
    }

    /// The selection in several formats, empty without one.
    pub async fn copy(&self) -> Result<Vec<ClipboardItem>, MnoteError> {
        let rx = self.query(|s| s.engine.fetch_clipboard_content()).await?;
        let (content, _) = worker(rx).await?;
        Ok(clipboard_items(content))
    }

    pub async fn cut(&self) -> Result<Vec<ClipboardItem>, MnoteError> {
        let rx = self.query(|s| s.engine.cut_clipboard_content()).await?;
        let (content, flags) = worker(rx).await?;
        self.query(move |s| {
            s.apply(flags);
        })
        .await?;
        Ok(clipboard_items(content))
    }

    /// Insert the most specific of the offered formats.
    pub async fn paste(
        &self,
        items: Vec<ClipboardItem>,
        position: Option<DocPoint>,
    ) -> Result<(), MnoteError> {
        type Matches = fn(&str) -> bool;
        const PREFERENCE: [(Matches, ImportKind); 4] = [
            (|m| m == StrokeContent::MIME_TYPE, ImportKind::StrokeContent),
            (|m| m == "image/svg+xml", ImportKind::Svg),
            (
                |m| matches!(m, "image/png" | "image/jpeg" | "image/tiff" | "image/bmp"),
                ImportKind::Bitmap,
            ),
            (|m| m.starts_with("text/plain"), ImportKind::PlainText),
        ];
        let found = PREFERENCE.iter().find_map(|(matches, kind)| {
            items
                .iter()
                .position(|i| matches(&i.mime))
                .map(|i| (i, *kind))
        });
        let Some((index, kind)) = found else {
            return Err(MnoteError::InvalidInput {
                message: "nothing that can be pasted".into(),
            });
        };
        let mut items = items;
        let options = ImportOptions {
            position,
            ..Default::default()
        };
        self.import(items.swap_remove(index).data, kind, options)
            .await
    }
}

fn clipboard_items(content: Vec<(Vec<u8>, String)>) -> Vec<ClipboardItem> {
    content
        .into_iter()
        .map(|(data, mime)| ClipboardItem { mime, data })
        .collect()
}
