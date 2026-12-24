//! The highlight of the selected strokes, kept while they are only moved around.

// Imports
use crate::store::{StrokeKey, StrokeStore, edit_pool};
use crate::strokes::Content;
use kurbo::Affine;
use rayon::iter::{IntoParallelIterator, ParallelIterator};
use rnote_compose::OverlayRecorder;
use rnote_compose::overlay::ItemGroup;
use std::sync::Mutex;
use tracing::error;

#[derive(Debug)]
struct Highlight {
    group: ItemGroup,
    keys: Vec<StrokeKey>,
    total_zoom: f64,
    /// The [StrokeStore::geometry_revision] that `group` with its transform shows.
    revision: u64,
}

/// Recording the highlight of thousands of strokes takes longer than a frame.
#[derive(Debug, Default)]
pub(super) struct HighlightCache(Mutex<Option<Highlight>>);

impl Clone for HighlightCache {
    fn clone(&self) -> Self {
        Self::default()
    }
}

impl HighlightCache {
    pub(super) fn get(
        &self,
        store: &StrokeStore,
        keys: &[StrokeKey],
        total_zoom: f64,
        image_scale: f64,
    ) -> ItemGroup {
        let mut cache = self.0.lock().unwrap_or_else(|e| e.into_inner());
        let revision = store.geometry_revision();

        if let Some(highlight) = cache.as_ref()
            && highlight.revision == revision
            && highlight.total_zoom == total_zoom
            && highlight.keys == keys
        {
            return highlight.group.clone();
        }

        let strokes = store.get_strokes_ref(keys);
        let items = edit_pool().install(|| {
            strokes
                .into_par_iter()
                .map(|stroke| {
                    let mut cx = OverlayRecorder::new(image_scale);
                    if let Err(e) = stroke.draw_highlight(&mut cx, total_zoom) {
                        error!("Failed to draw stroke highlight, Err: {e:?}");
                    }
                    cx.into_items()
                })
                .collect::<Vec<_>>()
        });
        let group = ItemGroup::new(items.into_iter().flatten().collect());

        *cache = Some(Highlight {
            group: group.clone(),
            keys: keys.to_vec(),
            total_zoom,
            revision,
        });
        group
    }

    /// Call after the highlighted strokes were all transformed by `transform`, with the store
    /// revision from before. The highlight then moves along instead of being recorded again.
    pub(super) fn transformed(&self, store: &StrokeStore, before: u64, transform: Affine) {
        let mut cache = self.0.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(highlight) = cache.as_mut()
            && highlight.revision == before
        {
            highlight.group.transform = transform * highlight.group.transform;
            highlight.revision = store.geometry_revision();
        }
    }
}
