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

/// The zoom the highlight is recorded for, in steps small enough that the outline width on screen
/// stays within 5 %. So the group, and what a host made from it, survives small zoom steps.
fn zoom_bucket(total_zoom: f64) -> f64 {
    const STEPS_PER_DOUBLING: f64 = 8.0;
    ((total_zoom.log2() * STEPS_PER_DOUBLING).round() / STEPS_PER_DOUBLING).exp2()
}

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
        let total_zoom = zoom_bucket(total_zoom);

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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn highlight_outlives_small_zoom_steps() {
        let store = StrokeStore::default();
        let cache = HighlightCache::default();
        let id = |zoom| cache.get(&store, &[], zoom, 1.0).id;

        let at_one = id(1.0);
        assert_eq!(id(1.02), at_one);
        assert_eq!(id(0.97), at_one);
        assert_ne!(id(1.2), at_one);

        for i in 0..1000 {
            let zoom = 0.1 * 1.006_f64.powi(i);
            assert!((zoom / zoom_bucket(zoom) - 1.0).abs() < 0.05);
        }
    }
}
