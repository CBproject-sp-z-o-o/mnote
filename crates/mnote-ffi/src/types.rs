//! The plain values crossing the UniFFI boundary.

// Imports
use rnote_compose::penevent::{KeyboardKey, ModifierKey, ShortcutKey as EngineShortcutKey};
use rnote_engine::document::Layout as EngineLayout;
use rnote_engine::pens::{PenMode as EnginePenMode, PenStyle as EnginePenStyle};
use rnote_engine::strokes::textstroke::{FontStyle, TextAttribute};
use std::collections::HashSet;

#[derive(Debug, Clone, thiserror::Error, uniffi::Error)]
pub enum MnoteError {
    /// The engine panicked. The document ignores everything from now on.
    #[error("the document engine crashed: {message}")]
    Poisoned { message: String },
    /// The document was closed.
    #[error("the document is closed")]
    Closed,
    /// The bytes could not be read as the given kind.
    #[error("loading failed: {message}")]
    Load { message: String },
    /// The document needs more memory than this machine can spare without asking the user. Open
    /// it with `allow_large` if they want to. Nothing is wrong with the file.
    #[error("the document needs about {needed_bytes} bytes of memory")]
    TooLarge {
        /// The size of the file decompressed.
        decompressed_bytes: u64,
        /// An estimate of the memory needed to open it.
        needed_bytes: u64,
    },
    /// An argument (usually JSON) is not acceptable.
    #[error("invalid input: {message}")]
    InvalidInput { message: String },
    /// Saving, exporting, importing or the clipboard failed.
    #[error("{message}")]
    Failed { message: String },
}

#[derive(Debug, Clone, Copy, Default, PartialEq, uniffi::Record)]
pub struct DocPoint {
    pub x: f64,
    pub y: f64,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, uniffi::Record)]
pub struct DocRect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

/// sRGB, straight alpha, components in 0..=1.
#[derive(Debug, Clone, Copy, Default, PartialEq, uniffi::Record)]
pub struct RgbaColor {
    pub r: f64,
    pub g: f64,
    pub b: f64,
    pub a: f64,
}

impl From<RgbaColor> for rnote_compose::Color {
    fn from(c: RgbaColor) -> Self {
        rnote_compose::Color {
            r: c.r,
            g: c.g,
            b: c.b,
            a: c.a,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum PenStyle {
    Brush,
    Shaper,
    Typewriter,
    Eraser,
    Selector,
    Tools,
}

impl From<PenStyle> for EnginePenStyle {
    fn from(s: PenStyle) -> Self {
        match s {
            PenStyle::Brush => Self::Brush,
            PenStyle::Shaper => Self::Shaper,
            PenStyle::Typewriter => Self::Typewriter,
            PenStyle::Eraser => Self::Eraser,
            PenStyle::Selector => Self::Selector,
            PenStyle::Tools => Self::Tools,
        }
    }
}

impl From<EnginePenStyle> for PenStyle {
    fn from(s: EnginePenStyle) -> Self {
        match s {
            EnginePenStyle::Brush => Self::Brush,
            EnginePenStyle::Shaper => Self::Shaper,
            EnginePenStyle::Typewriter => Self::Typewriter,
            EnginePenStyle::Eraser => Self::Eraser,
            EnginePenStyle::Selector => Self::Selector,
            EnginePenStyle::Tools => Self::Tools,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum PenMode {
    Pen,
    Eraser,
}

impl From<PenMode> for EnginePenMode {
    fn from(m: PenMode) -> Self {
        match m {
            PenMode::Pen => Self::Pen,
            PenMode::Eraser => Self::Eraser,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum DocLayout {
    FixedSize,
    ContinuousVertical,
    SemiInfinite,
    Infinite,
}

impl From<DocLayout> for EngineLayout {
    fn from(l: DocLayout) -> Self {
        match l {
            DocLayout::FixedSize => Self::FixedSize,
            DocLayout::ContinuousVertical => Self::ContinuousVertical,
            DocLayout::SemiInfinite => Self::SemiInfinite,
            DocLayout::Infinite => Self::Infinite,
        }
    }
}

impl From<EngineLayout> for DocLayout {
    fn from(l: EngineLayout) -> Self {
        match l {
            EngineLayout::FixedSize => Self::FixedSize,
            EngineLayout::ContinuousVertical => Self::ContinuousVertical,
            EngineLayout::SemiInfinite => Self::SemiInfinite,
            EngineLayout::Infinite => Self::Infinite,
        }
    }
}

/// Buttons and shortcuts the engine maps to actions (configurable in the pens config).
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ShortcutKey {
    StylusPrimaryButton,
    StylusSecondaryButton,
    MouseSecondaryButton,
    TouchTwoFingerLongPress,
    KeyboardCtrlSpace,
    DrawingPadButton0,
    DrawingPadButton1,
    DrawingPadButton2,
    DrawingPadButton3,
}

impl From<ShortcutKey> for EngineShortcutKey {
    fn from(k: ShortcutKey) -> Self {
        match k {
            ShortcutKey::StylusPrimaryButton => Self::StylusPrimaryButton,
            ShortcutKey::StylusSecondaryButton => Self::StylusSecondaryButton,
            ShortcutKey::MouseSecondaryButton => Self::MouseSecondaryButton,
            ShortcutKey::TouchTwoFingerLongPress => Self::TouchTwoFingerLongPress,
            ShortcutKey::KeyboardCtrlSpace => Self::KeyboardCtrlSpace,
            ShortcutKey::DrawingPadButton0 => Self::DrawingPadButton0,
            ShortcutKey::DrawingPadButton1 => Self::DrawingPadButton1,
            ShortcutKey::DrawingPadButton2 => Self::DrawingPadButton2,
            ShortcutKey::DrawingPadButton3 => Self::DrawingPadButton3,
        }
    }
}

/// A non-text key press. Committed text goes through `DocumentHandle.text`.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum EditKey {
    /// A single character, e.g. for shortcuts inside a pen. Only the first scalar is used.
    Character {
        value: String,
    },
    Backspace,
    Tab,
    Linefeed,
    Return,
    Escape,
    Delete,
    Up,
    Down,
    Left,
    Right,
    Home,
    End,
}

impl From<EditKey> for KeyboardKey {
    fn from(k: EditKey) -> Self {
        match k {
            EditKey::Character { value } => value.chars().next().map_or(Self::Unsupported, |c| {
                Self::Unicode(c).filter_convert_unicode_control_chars()
            }),
            EditKey::Backspace => Self::BackSpace,
            EditKey::Tab => Self::HorizontalTab,
            EditKey::Linefeed => Self::Linefeed,
            EditKey::Return => Self::CarriageReturn,
            EditKey::Escape => Self::Escape,
            EditKey::Delete => Self::Delete,
            EditKey::Up => Self::NavUp,
            EditKey::Down => Self::NavDown,
            EditKey::Left => Self::NavLeft,
            EditKey::Right => Self::NavRight,
            EditKey::Home => Self::Home,
            EditKey::End => Self::End,
        }
    }
}

/// Held modifier keys. The engine's "ctrl" is the primary modifier: hosts map Command to it.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, uniffi::Record)]
pub struct KeyModifiers {
    pub shift: bool,
    pub ctrl: bool,
    pub alt: bool,
}

impl KeyModifiers {
    pub(crate) fn to_engine(self) -> HashSet<ModifierKey> {
        [
            (self.shift, ModifierKey::KeyboardShift),
            (self.ctrl, ModifierKey::KeyboardCtrl),
            (self.alt, ModifierKey::KeyboardAlt),
        ]
        .into_iter()
        .filter_map(|(on, key)| on.then_some(key))
        .collect()
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum TextAttr {
    FontFamily { name: String },
    FontSize { size: f64 },
    FontWeight { weight: u16 },
    Color { color: RgbaColor },
    Italic { on: bool },
    Underline { on: bool },
    Strikethrough { on: bool },
}

impl From<TextAttr> for TextAttribute {
    fn from(a: TextAttr) -> Self {
        match a {
            TextAttr::FontFamily { name } => Self::FontFamily(name),
            TextAttr::FontSize { size } => Self::FontSize(size),
            TextAttr::FontWeight { weight } => Self::FontWeight(weight),
            TextAttr::Color { color } => Self::TextColor(color.into()),
            TextAttr::Italic { on } => Self::Style(if on {
                FontStyle::Italic
            } else {
                FontStyle::Regular
            }),
            TextAttr::Underline { on } => Self::Underline(on),
            TextAttr::Strikethrough { on } => Self::Strikethrough(on),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FileKind {
    Rnote,
    Xopp,
}

/// Content inserted into the open document.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ImportKind {
    Pdf,
    Svg,
    /// PNG, JPEG, ...
    Bitmap,
    /// UTF-8.
    PlainText,
    /// `application/rnote-stroke-content`, as produced by copy.
    StrokeContent,
}

#[derive(Debug, Clone, Default, uniffi::Record)]
pub struct ImportOptions {
    /// Document coordinates. Default: near the top left of the viewport.
    #[uniffi(default = None)]
    pub position: Option<DocPoint>,
    /// PDF only: zero-based first page, and number of pages.
    #[uniffi(default = None)]
    pub first_page: Option<u32>,
    #[uniffi(default = None)]
    pub page_count: Option<u32>,
    #[uniffi(default = None)]
    pub password: Option<String>,
}

#[derive(Debug, Clone, uniffi::Enum)]
pub enum ExportSpec {
    /// One SVG, PDF or Xopp. `prefs_json` is the engine's `DocExportPrefs`, default from the config.
    Document {
        title: String,
        prefs_json: Option<String>,
    },
    /// One SVG, PNG or JPEG per page. `DocPagesExportPrefs`.
    Pages { prefs_json: Option<String> },
    /// The selected strokes, empty if nothing is selected. `SelectionExportPrefs`.
    Selection { prefs_json: Option<String> },
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct ClipboardItem {
    pub mime: String,
    pub data: Vec<u8>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct SaveResult {
    pub data: Vec<u8>,
    /// `UiState.content_revision` of what was saved.
    pub content_revision: u64,
}

/// What made the engine report a new state.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, uniffi::Record)]
pub struct StateChange {
    pub refresh_ui: bool,
    pub store_modified: bool,
    pub view_modified: bool,
    pub resized: bool,
    pub zoomed: bool,
    pub deselect_color_setters: bool,
}

/// A snapshot of everything the interface shows. Newer has a higher `seq`.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct UiState {
    pub seq: u64,
    /// The last command (as returned by the calls that post one) reflected here.
    pub applied_command: u64,
    /// Grows with every change that needs saving.
    pub content_revision: u64,
    pub can_undo: bool,
    pub can_redo: bool,
    pub pen_style: PenStyle,
    pub pen_style_override: Option<PenStyle>,
    pub pen_mode: PenMode,
    pub handling_text_input: bool,
    pub has_selection: bool,
    pub layout: DocLayout,
    /// In document coordinates.
    pub document_bounds: DocRect,
    pub format_width: f64,
    pub format_height: f64,
}
