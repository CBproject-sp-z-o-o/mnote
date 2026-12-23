//! The UniFFI objects. (API freeze: stubs.)

// Imports
use crate::types::*;
use std::sync::Arc;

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

/// The version of the engine which wrote these `.rnote` bytes.
#[uniffi::export]
pub fn source_format_version(data: Vec<u8>) -> Result<String, MnoteError> {
    let _ = data;
    Err(stub())
}

fn stub() -> MnoteError {
    MnoteError::Failed {
        message: "not implemented yet".into(),
    }
}

/// Makes documents.
#[derive(Debug, Default, uniffi::Object)]
pub struct EngineCore {}

#[uniffi::export]
impl EngineCore {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::default()
    }

    /// `{"document": DocumentConfig, "engine": EngineConfig}`, the defaults.
    pub fn default_config_json(&self) -> String {
        String::from("{}")
    }

    /// An empty document. `config_json` has the shape of [EngineCore::default_config_json], all parts optional.
    #[uniffi::method(default(config_json = None, delegate = None))]
    pub fn new_document(
        &self,
        config_json: Option<String>,
        delegate: Option<Arc<dyn DocumentDelegate>>,
    ) -> Result<Arc<DocumentHandle>, MnoteError> {
        let _ = (config_json, delegate);
        Ok(Arc::new(DocumentHandle {}))
    }

    /// Open a file. Only the `engine` part of `config_json` applies, the rest comes from the file.
    #[uniffi::method(default(config_json = None, delegate = None))]
    pub async fn open(
        &self,
        data: Vec<u8>,
        kind: FileKind,
        config_json: Option<String>,
        delegate: Option<Arc<dyn DocumentDelegate>>,
    ) -> Result<Arc<DocumentHandle>, MnoteError> {
        let _ = (data, kind, config_json, delegate);
        Err(stub())
    }
}

/// One open document.
///
/// Calls returning `u64` post a command and return at once: commands, pen samples and ticks of
/// a document run in the order they were posted. The result shows up in a `UiState` whose
/// `applied_command` is at least the returned number. 0 means the document cannot take commands.
/// The `async` calls run after everything posted before them.
#[derive(Debug, uniffi::Object)]
pub struct DocumentHandle {}

#[uniffi::export]
impl DocumentHandle {
    /// The id used by the C interface.
    pub fn id(&self) -> u64 {
        0
    }
    /// Stops the engine thread and waits for it. Later calls fail. Also happens on release.
    pub fn close(&self) {}
    /// Wait until everything posted before is processed.
    pub async fn flush(&self) -> Result<UiState, MnoteError> {
        Err(stub())
    }
    /// The last published state, without waiting.
    pub fn ui_state(&self) -> Result<UiState, MnoteError> {
        Err(stub())
    }
    /// For opened `.rnote` files the version which wrote them, else none.
    pub fn source_format_version(&self) -> Option<String> {
        None
    }

    /// Inactive documents drop their rendering and publish no frames.
    pub fn set_active(&self, active: bool) -> u64 {
        let _ = active;
        0
    }

    // Saving, export, import. These only snapshot on the engine thread.

    pub async fn save(&self, file_name: String) -> Result<SaveResult, MnoteError> {
        let _ = file_name;
        Err(stub())
    }
    /// One entry per exported file.
    pub async fn export(&self, spec: ExportSpec) -> Result<Vec<Vec<u8>>, MnoteError> {
        let _ = spec;
        Err(stub())
    }
    /// Insert content, using the import prefs of the engine config.
    pub async fn import(
        &self,
        data: Vec<u8>,
        kind: ImportKind,
        options: ImportOptions,
    ) -> Result<(), MnoteError> {
        let _ = (data, kind, options);
        Err(stub())
    }
    /// A PNG fitting into `max_px` squared: of the content, or of page `page` (see `page_bounds`).
    pub async fn thumbnail(&self, max_px: u32, page: Option<u32>) -> Result<Vec<u8>, MnoteError> {
        let _ = (max_px, page);
        Err(stub())
    }
    /// Pages with content, in document coordinates.
    pub async fn page_bounds(&self) -> Result<Vec<DocRect>, MnoteError> {
        Err(stub())
    }

    // History

    pub fn undo(&self) -> u64 {
        0
    }
    pub fn redo(&self) -> u64 {
        0
    }

    // Pens

    pub fn set_pen_style(&self, style: PenStyle) -> u64 {
        let _ = style;
        0
    }
    /// A temporary style, dropped after the next finished pen action.
    pub fn set_pen_style_override(&self, style: Option<PenStyle>) -> u64 {
        let _ = style;
        0
    }
    pub fn set_pen_mode(&self, mode: PenMode) -> u64 {
        let _ = mode;
        0
    }
    pub fn shortcut(&self, key: ShortcutKey) -> u64 {
        let _ = key;
        0
    }

    // Keyboard and text

    pub fn key(&self, key: EditKey, modifiers: KeyModifiers) -> u64 {
        let _ = (key, modifiers);
        0
    }
    /// Committed text from the keyboard or input method, for the typewriter.
    pub fn text(&self, text: String) -> u64 {
        let _ = text;
        0
    }
    /// Start a new text box (switches to the typewriter).
    pub fn insert_text(&self, text: String, position: Option<DocPoint>) -> u64 {
        let _ = (text, position);
        0
    }
    /// Toggle the attribute on the selected text.
    pub fn toggle_text_attribute(&self, attribute: TextAttr) -> u64 {
        let _ = attribute;
        0
    }
    /// Set the attribute on the selected text.
    pub fn add_text_attribute(&self, attribute: TextAttr) -> u64 {
        let _ = attribute;
        0
    }
    pub fn remove_text_attributes(&self) -> u64 {
        0
    }
    /// Color of the selected text, or of the whole text box.
    pub fn set_text_color(&self, color: RgbaColor) -> u64 {
        let _ = color;
        0
    }
    pub fn select_word(&self) -> u64 {
        0
    }
    pub fn select_line(&self) -> u64 {
        0
    }

    // Configuration, as the engine's JSON

    pub async fn pens_config_json(&self) -> Result<String, MnoteError> {
        Err(stub())
    }
    pub fn set_pens_config_json(&self, json: String) -> Result<u64, MnoteError> {
        let _ = json;
        Err(stub())
    }
    pub async fn engine_config_json(&self) -> Result<String, MnoteError> {
        Err(stub())
    }
    pub fn set_engine_config_json(&self, json: String) -> Result<u64, MnoteError> {
        let _ = json;
        Err(stub())
    }
    pub async fn document_config_json(&self) -> Result<String, MnoteError> {
        Err(stub())
    }
    pub fn set_document_config_json(&self, json: String) -> Result<u64, MnoteError> {
        let _ = json;
        Err(stub())
    }
    pub fn set_layout(&self, layout: DocLayout) -> u64 {
        let _ = layout;
        0
    }

    // Pages, in the fixed size layout

    pub fn add_page(&self) -> u64 {
        0
    }
    pub fn remove_page(&self) -> u64 {
        0
    }
    /// Scroll to the origin, fitting a page into `viewport_width` if given.
    pub fn return_to_origin(&self, viewport_width: Option<f64>) -> u64 {
        let _ = viewport_width;
        0
    }

    // Selection and clipboard

    pub fn select_all(&self) -> u64 {
        0
    }
    pub fn deselect_all(&self) -> u64 {
        0
    }
    pub fn duplicate_selection(&self) -> u64 {
        0
    }
    pub fn delete_selection(&self) -> u64 {
        0
    }
    pub fn invert_selection_colors(&self) -> u64 {
        0
    }
    pub fn set_selection_stroke_color(&self, color: RgbaColor) -> u64 {
        let _ = color;
        0
    }
    pub fn set_selection_fill_color(&self, color: RgbaColor) -> u64 {
        let _ = color;
        0
    }
    /// Delete all strokes.
    pub fn clear(&self) -> u64 {
        0
    }
    /// The selection in several formats, empty without one.
    pub async fn copy(&self) -> Result<Vec<ClipboardItem>, MnoteError> {
        Err(stub())
    }
    pub async fn cut(&self) -> Result<Vec<ClipboardItem>, MnoteError> {
        Err(stub())
    }
    /// Insert the most specific of the offered formats.
    pub async fn paste(
        &self,
        items: Vec<ClipboardItem>,
        position: Option<DocPoint>,
    ) -> Result<(), MnoteError> {
        let _ = (items, position);
        Err(stub())
    }
}
