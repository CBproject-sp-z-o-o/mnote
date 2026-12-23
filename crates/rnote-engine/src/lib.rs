#![warn(missing_debug_implementations)]
#![allow(clippy::field_reassign_with_default)]
#![allow(clippy::single_match)]
#![allow(clippy::derivable_impls)]
//#![warn(missing_docs)]

//! The rnote-engine crate is the core of Rnote. It holds the strokes store, the pens, has methods for importing / exporting, rendering, etc.. .
//!
//! The main entry point is the [Engine] struct.

// Modules
#[cfg(feature = "audio")]
pub mod audioplayer;
pub mod camera;
pub mod document;
pub mod drawable;
pub mod engine;
pub mod ext;
pub mod fileformats;
pub mod image;
pub mod pens;
pub mod selectioncollision;
pub mod snap;
pub mod store;
pub mod strokes;
pub mod svg;
pub mod tasks;
pub mod utils;
pub mod widgetflags;

// Re-exports
#[cfg(feature = "audio")]
pub use audioplayer::AudioPlayer;
pub use camera::Camera;
pub use document::Document;
pub use drawable::Drawable;
pub use drawable::DrawableOnDoc;
pub use engine::Engine;
pub use image::Image;
pub use pens::PenHolder;
pub use selectioncollision::SelectionCollision;
pub use store::StrokeStore;
pub use svg::Svg;
pub use widgetflags::WidgetFlags;

// Renames
extern crate parry2d_f64 as p2d;

/// Load the fonts before they are needed. Call once at startup, on the thread that drives the engine.
///
/// The font map is loaded lazily per thread, which otherwise costs tens of milliseconds at the first
/// stroke. This loads it on the calling thread and, once per process, on every rayon worker.
pub fn prewarm() {
    static WORKERS: std::sync::Once = std::sync::Once::new();

    drop(piet_cairo::CairoText::new());
    WORKERS.call_once(|| {
        rayon::broadcast(|_| drop(piet_cairo::CairoText::new()));
    });
}
