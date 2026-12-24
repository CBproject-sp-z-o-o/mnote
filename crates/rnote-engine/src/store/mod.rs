// Modules
pub mod chrono_comp;
pub mod keytree;
pub mod render_comp;
pub mod selection_comp;
pub mod stroke_comp;
pub mod trash_comp;

// Re-exports
pub use chrono_comp::ChronoComponent;
use keytree::KeyTree;
pub use render_comp::RenderComponent;
pub use selection_comp::SelectionComponent;
pub use trash_comp::TrashComponent;

// Imports
use self::chrono_comp::StrokeLayer;
use crate::Document;
use crate::WidgetFlags;
use crate::document::Layout;
use crate::engine::EngineSnapshot;
use crate::strokes::{Content, Stroke};
use p2d::bounding_volume::Aabb;
use rayon::iter::{IntoParallelIterator, IntoParallelRefMutIterator, ParallelIterator};
use rnote_compose::shapes::Shapeable;
use serde::{Deserialize, Serialize};
use slotmap::{SecondaryMap, SlotMap};
use std::collections::{HashSet, VecDeque};
use std::sync::{Arc, LazyLock};
use std::time::Instant;
use tracing::debug;

slotmap::new_key_type! {
    pub struct StrokeKey;
}

/// The threads for work that the engine waits for.
///
/// Not the global pool: that one renders strokes, and work handed to it waits until the queued
/// renderings are done.
pub(crate) fn edit_pool() -> &'static rayon::ThreadPool {
    static POOL: LazyLock<rayon::ThreadPool> = LazyLock::new(|| {
        rayon::ThreadPoolBuilder::new()
            .thread_name(|i| format!("rnote-edit-{i}"))
            .start_handler(|_| set_interactive_priority())
            .build()
            .expect("starting the edit threads failed")
    });
    &POOL
}

/// Whether both entries show the same document: the same strokes, in the same order.
fn same_content(a: &HistoryEntry, b: &HistoryEntry) -> bool {
    let order = |entry: &HistoryEntry| {
        let mut keys: Vec<StrokeKey> = entry.stroke_components.keys().collect();
        keys.sort_by_key(|&key| entry.chrono_components.get(key).map(|c| (c.layer, **c)));
        keys
    };
    let trashed = |entry: &HistoryEntry, key| entry.trash_components.get(key).map(|c| c.trashed);

    a.stroke_components.len() == b.stroke_components.len()
        && a.stroke_components.iter().all(|(key, stroke)| {
            b.stroke_components
                .get(key)
                .is_some_and(|other| Arc::ptr_eq(stroke, other))
                && trashed(a, key) == trashed(b, key)
        })
        && order(a) == order(b)
}

/// The pointer handling waits for these threads, so they go before the background renderings.
fn set_interactive_priority() {
    #[cfg(target_vendor = "apple")]
    {
        unsafe extern "C" {
            fn pthread_set_qos_class_self_np(qos_class: u32, relative_priority: i32) -> i32;
        }
        const QOS_CLASS_USER_INTERACTIVE: u32 = 0x21;
        // SAFETY: only changes the scheduling of the calling thread. Failing leaves it as it was.
        unsafe { pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0) };
    }
}

/// The document geometry, as far as undo restores it.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct DocumentGeometry {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
    /// Geometry is only restored while format size and layout are unchanged.
    pub format_size: p2d::math::Vector2,
    pub layout: Layout,
}

impl From<&Document> for DocumentGeometry {
    fn from(document: &Document) -> Self {
        Self {
            x: document.x,
            y: document.y,
            width: document.width,
            height: document.height,
            format_size: document.config.format.size(),
            layout: document.config.layout,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default, rename = "history_entry")]
pub struct HistoryEntry {
    #[serde(rename = "stroke_components")]
    pub stroke_components: Arc<SlotMap<StrokeKey, Arc<Stroke>>>,
    #[serde(rename = "trash_components")]
    pub trash_components: Arc<SecondaryMap<StrokeKey, Arc<TrashComponent>>>,
    #[serde(rename = "chrono_components")]
    pub chrono_components: Arc<SecondaryMap<StrokeKey, Arc<ChronoComponent>>>,
    #[serde(rename = "chrono_counter")]
    pub chrono_counter: u32,
    /// Only known for entries around page operations. In memory only.
    #[serde(skip)]
    pub document_geometry: Option<DocumentGeometry>,
}

impl Default for HistoryEntry {
    fn default() -> Self {
        Self {
            stroke_components: Arc::new(SlotMap::with_key()),
            trash_components: Arc::new(SecondaryMap::new()),
            chrono_components: Arc::new(SecondaryMap::new()),

            chrono_counter: 0,
            document_geometry: None,
        }
    }
}

/// StrokeStore implements a Entity - Component - System pattern.
/// The Entities are the StrokeKey's, which represent a stroke. There are different components for them:
///     * 'stroke_components': Holds state about geometric properties. These components are special in the way that they are the primary map.
///         A new stroke must have this component. (another name for them could be 'geometric_components')
///     * 'trash_components': Holds state whether the strokes are trashed
///     * 'selection_components': Holds state whether the strokes are selected
///     * 'chrono_components': Holds state about the chronological ordering
///     * 'render_components': Holds state about the rendering.
///
/// The systems are implemented as methods on StrokesStore, loosely categorized to the different components (but often modify others as well).
/// Most systems take a key or a slice of keys, and iterate with them over the different components.
/// There also is a different category of methods which return filtered keys.
#[derive(Debug, Serialize, Deserialize)]
#[serde(default, rename = "stroke_store")]
pub struct StrokeStore {
    // Components
    #[serde(rename = "stroke_components")]
    stroke_components: Arc<SlotMap<StrokeKey, Arc<Stroke>>>,
    #[serde(rename = "trash_components")]
    trash_components: Arc<SecondaryMap<StrokeKey, Arc<TrashComponent>>>,
    #[serde(rename = "selection_components")]
    selection_components: Arc<SecondaryMap<StrokeKey, Arc<SelectionComponent>>>,
    #[serde(rename = "chrono_components")]
    chrono_components: Arc<SecondaryMap<StrokeKey, Arc<ChronoComponent>>>,
    /// Incrementing counter for chrono_components.
    ///
    /// Value must be kept equal to the [ChronoComponent] of the newest inserted or modified stroke.
    #[serde(rename = "chrono_counter")]
    chrono_counter: u32,
    /// Strokes from a file with geometry that cannot be drawn. Their bounds are meaningless, so
    /// they are left out of everything that goes by place: showing, selecting, erasing and
    /// recolouring, moving with vertical space, removing a page. They are saved as they came.
    /// Clearing the document removes them like all others.
    undrawable: HashSet<StrokeKey>,
    #[serde(skip)]
    render_components: SecondaryMap<StrokeKey, RenderComponent>,
    #[serde(skip)]
    history: VecDeque<HistoryEntry>,
    /// The index of the current live document in the history stack.
    #[serde(skip)]
    live_index: usize,
    /// An rtree backed by the slotmap store, for faster spatial queries.
    ///
    /// Needs to be updated with `update_with_key()` when strokes changed their geometry or position!
    #[serde(skip)]
    key_tree: KeyTree,
    /// See [Self::geometry_revision].
    #[serde(skip)]
    geometry_revision: u64,
    /// Changes whenever the history does.
    #[serde(skip)]
    history_revision: u64,
}

/// The state of the store at the start of a pen input, to discard it.
#[derive(Debug, Clone)]
pub(crate) struct StoreCheckpoint {
    state: HistoryEntry,
    selection_components: Arc<SecondaryMap<StrokeKey, Arc<SelectionComponent>>>,
    history_revision: u64,
}

impl Default for StrokeStore {
    fn default() -> Self {
        Self {
            stroke_components: Arc::new(SlotMap::with_key()),
            trash_components: Arc::new(SecondaryMap::new()),
            selection_components: Arc::new(SecondaryMap::new()),
            chrono_components: Arc::new(SecondaryMap::new()),
            render_components: SecondaryMap::new(),

            // Start off with state in the history
            history: VecDeque::from(vec![HistoryEntry::default()]),
            live_index: 0,

            key_tree: KeyTree::default(),

            chrono_counter: 0,
            undrawable: HashSet::new(),
            geometry_revision: 0,
            history_revision: 0,
        }
    }
}

impl StrokeStore {
    /// Max length of the history.
    pub(crate) const HISTORY_MAX_LEN: usize = 100;

    /// Import from a engine snapshot. A loaded strokes store should always be imported with this method.
    ///
    /// The store then needs to update its rendering.
    pub(crate) fn import_from_snapshot(&mut self, snapshot: EngineSnapshot) -> WidgetFlags {
        let mut widget_flags = WidgetFlags::default();

        widget_flags |= self.clear();
        self.geometry_revision += 1;
        self.stroke_components = snapshot.stroke_components;
        self.chrono_components = snapshot.chrono_components;
        self.chrono_counter = snapshot.chrono_counter;
        self.undrawable = self
            .stroke_components
            .iter()
            .filter(|(_, stroke)| !stroke.is_drawable())
            .map(|(key, _)| key)
            .collect();

        // All geometries in parallel, then the tree in one go.
        let mut strokes: Vec<(StrokeKey, &mut Arc<Stroke>)> =
            Arc::make_mut(&mut self.stroke_components)
                .iter_mut()
                .collect();
        let tree_objects = edit_pool().install(|| {
            strokes
                .par_iter_mut()
                .map(|(key, stroke)| {
                    let stroke = Arc::make_mut(stroke);
                    stroke.update_geometry();
                    (*key, stroke.bounds())
                })
                .collect()
        });
        self.key_tree.rebuild_from_vec(tree_objects);

        self.rebuild_selection_components_slotmap();
        self.rebuild_trash_components_slotmap();
        self.rebuild_render_components_slotmap();
        widget_flags |= self.clear_history(self.create_history_entry());
        widget_flags
    }

    /// Rebuild the rtree with the current stored strokes keys and bounds.
    ///
    /// Bounds are only computed for the strokes that are not the same as in `previous`.
    fn rebuild_rtree(&mut self, previous: &SlotMap<StrokeKey, Arc<Stroke>>) {
        let strokes: Vec<(StrokeKey, &Arc<Stroke>, Option<Aabb>)> = self
            .stroke_components
            .iter()
            .map(|(key, stroke)| {
                let kept = previous
                    .get(key)
                    .filter(|previous| Arc::ptr_eq(previous, stroke))
                    .filter(|_| !self.key_tree.is_floating(key))
                    .and_then(|_| self.key_tree.bounds_of(key));
                (key, stroke, kept)
            })
            .collect();
        let tree_objects = edit_pool().install(|| {
            strokes
                .into_par_iter()
                .map(|(key, stroke, kept)| (key, kept.unwrap_or_else(|| stroke.bounds())))
                .collect()
        });
        self.key_tree.rebuild_from_vec(tree_objects);
    }

    /// Checks the equality of current state to all fields of the given history entry,
    /// doing pointer compares when they are wrapped inside Arc's.
    fn eq_w_history_entry(&self, history_entry: &HistoryEntry) -> bool {
        Arc::ptr_eq(&self.stroke_components, &history_entry.stroke_components)
            && Arc::ptr_eq(&self.trash_components, &history_entry.trash_components)
            && Arc::ptr_eq(&self.chrono_components, &history_entry.chrono_components)
            && self.chrono_counter == history_entry.chrono_counter
    }

    /// Create a history entry from the current state.
    pub(crate) fn create_history_entry(&self) -> HistoryEntry {
        HistoryEntry {
            stroke_components: Arc::clone(&self.stroke_components),
            trash_components: Arc::clone(&self.trash_components),
            chrono_components: Arc::clone(&self.chrono_components),
            chrono_counter: self.chrono_counter,
            document_geometry: None,
        }
    }

    pub(crate) fn checkpoint(&self) -> StoreCheckpoint {
        StoreCheckpoint {
            state: self.create_history_entry(),
            selection_components: Arc::clone(&self.selection_components),
            history_revision: self.history_revision,
        }
    }

    /// Whether the history is still the one the checkpoint was taken with.
    pub(crate) fn checkpoint_is_current(&self, checkpoint: &StoreCheckpoint) -> bool {
        self.history_revision == checkpoint.history_revision
    }

    /// Go back to the checkpoint without touching the history. Returns whether anything changed.
    pub(crate) fn restore_checkpoint(&mut self, checkpoint: StoreCheckpoint) -> bool {
        let strokes_changed = !self.eq_w_history_entry(&checkpoint.state);
        if strokes_changed {
            self.import_history_entry(checkpoint.state);
        }
        let selection_changed =
            !Arc::ptr_eq(&self.selection_components, &checkpoint.selection_components);
        self.selection_components = checkpoint.selection_components;

        strokes_changed || selection_changed
    }

    /// Remove a stroke from the document and from every history entry. Entries that differ from
    /// the one before only by it are dropped, so no empty undo step remains.
    pub(crate) fn purge_stroke(&mut self, key: StrokeKey) -> WidgetFlags {
        let mut widget_flags = WidgetFlags::default();
        let before = self.create_history_entry();

        if self.remove_stroke(key).is_some() {
            widget_flags.store_modified = true;
            self.geometry_revision += 1;
        }

        let mut changed = Vec::new();
        for (i, entry) in self.history.iter_mut().enumerate() {
            if !entry.stroke_components.contains_key(key) {
                continue;
            }
            // Keep sharing with the current state where the entry did, so it still equals it.
            if Arc::ptr_eq(&entry.stroke_components, &before.stroke_components) {
                entry.stroke_components = Arc::clone(&self.stroke_components);
            } else {
                Arc::make_mut(&mut entry.stroke_components).remove(key);
            }
            if Arc::ptr_eq(&entry.trash_components, &before.trash_components) {
                entry.trash_components = Arc::clone(&self.trash_components);
            } else {
                Arc::make_mut(&mut entry.trash_components).remove(key);
            }
            if Arc::ptr_eq(&entry.chrono_components, &before.chrono_components) {
                entry.chrono_components = Arc::clone(&self.chrono_components);
            } else {
                Arc::make_mut(&mut entry.chrono_components).remove(key);
            }
            changed.push(i);
        }
        // from the back, so the indices stay good
        for i in changed.into_iter().rev() {
            if i > 0 && same_content(&self.history[i - 1], &self.history[i]) {
                self.history.remove(i);
                if self.live_index >= i {
                    self.live_index -= 1;
                }
            }
        }
        self.history_revision += 1;

        widget_flags.hide_undo = Some(!self.can_undo());
        widget_flags.hide_redo = Some(!self.can_redo());
        widget_flags
    }

    /// Remember the document geometry of the live history entry. Call before changing it.
    pub(crate) fn stamp_geometry(&mut self, document: &Document) {
        self.history[self.live_index].document_geometry = Some(document.into());
    }

    /// Like [Self::record], but also records when only the document geometry changed.
    pub(crate) fn record_geometry(&mut self, document: &Document) -> WidgetFlags {
        let mut widget_flags = WidgetFlags::default();
        let mut current = self.create_history_entry();
        current.document_geometry = Some(document.into());
        let live = &self.history[self.live_index];

        if !self.eq_w_history_entry(live) || live.document_geometry != current.document_geometry {
            self.push_history_entry(current);
        }

        widget_flags.hide_undo = Some(!self.can_undo());
        widget_flags.hide_redo = Some(!self.can_redo());

        widget_flags
    }

    /// The document geometry of the live history entry, if known.
    pub(crate) fn live_geometry(&self) -> Option<DocumentGeometry> {
        self.history[self.live_index].document_geometry
    }

    fn push_history_entry(&mut self, entry: HistoryEntry) {
        self.history_revision += 1;
        // as soon as the current state is recorded, remove the future
        self.history.truncate(self.live_index + 1);

        self.history.push_back(entry);
        self.live_index += 1;

        // truncate history if necessary
        while self.history.len() > Self::HISTORY_MAX_LEN {
            self.history.pop_front();
            self.live_index -= 1;
        }
    }

    /// Import the given history entry and replaces the current state with it.
    fn import_history_entry(&mut self, history_entry: HistoryEntry) {
        self.geometry_revision += 1;
        let previous = std::mem::replace(
            &mut self.stroke_components,
            Arc::clone(&history_entry.stroke_components),
        );
        self.trash_components = Arc::clone(&history_entry.trash_components);
        self.chrono_components = Arc::clone(&history_entry.chrono_components);
        self.chrono_counter = history_entry.chrono_counter;

        // Since we don't store the rtree in the history, we need to rebuild it.
        self.rebuild_rtree(&previous);
        self.rebuild_selection_components_slotmap();
        // Rebuild but retain the render components for the strokes that are found in the history entry.
        // This ensures that we are able to continue displaying the strokes after undo/redo while they are rerendered.
        self.rebuild_retain_valid_keys_render_components();

        // The renderings of strokes that did not change stay good. Trashed ones too, they may
        // come back.
        for (key, render_comp) in self.render_components.iter_mut() {
            let unchanged = match (previous.get(key), self.stroke_components.get(key)) {
                (Some(previous), Some(stroke)) => Arc::ptr_eq(previous, stroke),
                _ => false,
            };
            if !unchanged {
                render_comp.set_dirty();
            }
        }
    }

    /// Record the current state and save it in the history.
    pub(crate) fn record(&mut self, _now: Instant) -> WidgetFlags {
        let mut widget_flags = WidgetFlags::default();

        // Compared with the live entry: after undo, later entries are the redo ones.
        if self
            .history
            .get(self.live_index)
            .map(|live| !self.eq_w_history_entry(live))
            .unwrap_or(true)
        {
            self.push_history_entry(self.create_history_entry());
        } else {
            debug!("State has not changed, no need to record.");
        }

        widget_flags.hide_undo = Some(!self.can_undo());
        widget_flags.hide_redo = Some(!self.can_redo());

        widget_flags
    }

    /// Update the state of the latest history entry with the current document state.
    pub(crate) fn update_latest_history_entry(&mut self, _now: Instant) -> WidgetFlags {
        let mut widget_flags = WidgetFlags::default();

        if self
            .history
            .get(self.live_index)
            .map(|live| !self.eq_w_history_entry(live))
            .unwrap_or(true)
        {
            // as soon as the current state is recorded, remove the future
            self.history.truncate(self.live_index + 1);

            let mut current = self.create_history_entry();
            current.document_geometry = self.history[self.live_index].document_geometry;
            self.history[self.live_index] = current;
            self.history_revision += 1;
        } else {
            debug!("State has not changed, no need to update history with current state.");
        }

        widget_flags.hide_undo = Some(!self.can_undo());
        widget_flags.hide_redo = Some(!self.can_redo());

        widget_flags
    }

    /// Undo the latest changes.
    ///
    /// Should only be called from inside the engine undo wrapper function.
    pub(crate) fn undo(&mut self, _now: Instant) -> WidgetFlags {
        let mut widget_flags = WidgetFlags::default();

        if !self.can_undo() {
            return widget_flags;
        }

        let prev = self.history[self.live_index - 1].clone();
        self.import_history_entry(prev);
        self.live_index -= 1;
        self.history_revision += 1;

        widget_flags.hide_undo = Some(!self.can_undo());
        widget_flags.hide_redo = Some(!self.can_redo());
        widget_flags.store_modified = true;

        widget_flags
    }

    /// Redo the latest changes.
    ///
    /// Should only be called from inside the engine redo wrapper function.
    pub(crate) fn redo(&mut self, _now: Instant) -> WidgetFlags {
        let mut widget_flags = WidgetFlags::default();

        if !self.can_redo() {
            return widget_flags;
        }

        let next = self.history[self.live_index + 1].clone();
        self.import_history_entry(next);
        self.live_index += 1;
        self.history_revision += 1;

        widget_flags.hide_undo = Some(!self.can_undo());
        widget_flags.hide_redo = Some(!self.can_redo());
        widget_flags.store_modified = true;

        widget_flags
    }

    pub(crate) fn can_undo(&self) -> bool {
        self.live_index > 0
    }

    pub(crate) fn can_redo(&self) -> bool {
        self.live_index < self.history.len() - 1
    }

    /// Clear the history.
    pub(crate) fn clear_history(&mut self, initial_state: HistoryEntry) -> WidgetFlags {
        let mut widget_flags = WidgetFlags::default();

        self.history_revision += 1;
        self.history = VecDeque::from(vec![initial_state]);
        self.live_index = 0;

        widget_flags.hide_undo = Some(true);
        widget_flags.hide_redo = Some(true);

        widget_flags
    }

    /// Insert a new stroke into the store.
    ///
    /// Optionally a desired layer can be specified, or the default stroke layer is used.
    ///
    /// The stroke then needs to update its rendering.
    pub(crate) fn insert_stroke(
        &mut self,
        stroke: Stroke,
        layer: Option<StrokeLayer>,
    ) -> StrokeKey {
        let bounds = stroke.bounds();
        let key = self.insert_stroke_unindexed(stroke, layer);
        self.key_tree.insert_with_key(key, bounds);
        key
    }

    /// [Self::insert_stroke] without the R-tree. Call [Self::index_strokes] with the keys after
    /// inserting many strokes.
    fn insert_stroke_unindexed(&mut self, stroke: Stroke, layer: Option<StrokeLayer>) -> StrokeKey {
        let layer = layer.unwrap_or_else(|| stroke.extract_default_layer());

        let drawable = stroke.is_drawable();
        let key = Arc::make_mut(&mut self.stroke_components).insert(Arc::new(stroke));
        if !drawable {
            self.undrawable.insert(key);
        }
        self.chrono_counter = self.chrono_counter.saturating_add(1);

        Arc::make_mut(&mut self.trash_components).insert(key, Arc::new(TrashComponent::default()));
        Arc::make_mut(&mut self.selection_components)
            .insert(key, Arc::new(SelectionComponent::default()));
        Arc::make_mut(&mut self.chrono_components).insert(
            key,
            Arc::new(ChronoComponent::new(self.chrono_counter, layer)),
        );
        self.render_components
            .insert(key, RenderComponent::default());

        key
    }

    /// Put the bounds of strokes into the R-tree.
    fn index_strokes(&mut self, keys: &[StrokeKey]) {
        let strokes: Vec<(StrokeKey, &Arc<Stroke>)> = keys
            .iter()
            .filter_map(|&key| Some((key, self.stroke_components.get(key)?)))
            .collect();
        let bounds = edit_pool().install(|| {
            strokes
                .into_par_iter()
                .map(|(key, stroke)| (key, stroke.bounds()))
                .collect()
        });
        self.key_tree.update_with_keys(bounds);
    }

    /// Permanently remove a stroke with the given key from the store.
    pub(crate) fn remove_stroke(&mut self, key: StrokeKey) -> Option<Stroke> {
        Arc::make_mut(&mut self.trash_components).remove(key);
        Arc::make_mut(&mut self.selection_components).remove(key);
        Arc::make_mut(&mut self.chrono_components).remove(key);
        self.render_components.remove(key);
        self.undrawable.remove(&key);

        self.key_tree.remove_with_key(key);
        Arc::make_mut(&mut self.stroke_components)
            .remove(key)
            .map(|stroke| (*stroke).clone())
    }

    /// Clears the entire store.
    pub(super) fn clear(&mut self) -> WidgetFlags {
        Arc::make_mut(&mut self.stroke_components).clear();
        Arc::make_mut(&mut self.trash_components).clear();
        Arc::make_mut(&mut self.selection_components).clear();
        Arc::make_mut(&mut self.chrono_components).clear();
        self.undrawable.clear();

        self.chrono_counter = 0;
        let widget_flags = self.clear_history(HistoryEntry::default());

        self.render_components.clear();
        self.key_tree.clear();

        widget_flags
    }
}

#[cfg(test)]
mod tests {
    use crate::Engine;
    use crate::strokes::resize::ImageSizeOption;
    use crate::strokes::{BrushStroke, Content, Stroke};
    use p2d::bounding_volume::{Aabb, BoundingVolume};
    use p2d::math::Vector2;
    use rnote_compose::Color;
    use rnote_compose::Transformable;
    use rnote_compose::penpath::{Element, Segment};
    use rnote_compose::shapes::Shapeable;
    use std::collections::HashSet;
    use std::time::Instant;

    /// [super::StrokeStore::content_bounds] relies on the R-tree holding the real bounds.
    fn assert_tree_is_exact(engine: &Engine, after: &str) {
        let tree = engine.store.key_tree.iter().collect::<Vec<_>>();
        assert_eq!(
            tree.len(),
            engine.store.stroke_components.len(),
            "{after}: number of strokes"
        );
        for (key, bounds) in tree {
            let real = engine.store.stroke_components[key].bounds();
            // The entries of strokes being dragged are outdated on purpose.
            if !engine.store.key_tree.is_floating(key) {
                assert_eq!(bounds, real, "{after}");
            }
        }
    }

    /// The queries have to see dragged strokes where they are.
    fn assert_queries_are_exact(engine: &Engine, area: Aabb, after: &str) {
        let store = &engine.store;
        let brute_force = store
            .stroke_components
            .iter()
            .filter(|(_, stroke)| stroke.bounds().intersects(&area))
            .map(|(key, _)| key)
            .collect::<HashSet<_>>();
        let found = store.keys_unordered_intersecting_bounds(area);
        assert_eq!(found.len(), brute_force.len(), "{after}");
        assert_eq!(
            found.into_iter().collect::<HashSet<_>>(),
            brute_force,
            "{after}"
        );
        let approx = store
            .keys_approx_intersecting_bounds(area)
            .into_iter()
            .collect::<HashSet<_>>();
        assert!(approx.is_superset(&brute_force), "{after}: approximate");
        let content = store
            .stroke_keys_unordered()
            .into_iter()
            .map(|key| store.stroke_components[key].bounds())
            .reduce(|a, b| a.merged(&b));
        assert_eq!(store.content_bounds(), content, "{after}: content");
    }

    fn line(y: f64) -> Stroke {
        let mut stroke =
            BrushStroke::new(Element::new(Vector2::new(10.0, y), 0.5), Default::default());
        stroke.extend_w_segments((1..=40).map(|i| Segment::LineTo {
            end: Element::new(Vector2::new(10.0 + 5.0 * i as f64, y + i as f64), 0.5),
        }));
        stroke.update_geometry();
        Stroke::BrushStroke(stroke)
    }

    #[test]
    fn tree_bounds_follow_every_edit() {
        let mut engine = Engine::default();
        let _rx = engine.take_engine_tasks_rx().unwrap();
        let _ = engine.import_generated_content(vec![(line(10.0), None)], false);
        assert_tree_is_exact(&engine, "insert");

        let keys = engine.store.stroke_keys_unordered();
        engine
            .store
            .translate_strokes(&keys, Vector2::new(3.0, 7.0));
        assert_tree_is_exact(&engine, "translate");
        engine
            .store
            .rotate_strokes(&keys, 0.7, Vector2::new(50.0, 50.0));
        assert_tree_is_exact(&engine, "rotate");
        engine.store.scale_strokes_with_pivot(
            &keys,
            Vector2::new(2.0, 0.5),
            Vector2::new(9.0, 9.0),
        );
        assert_tree_is_exact(&engine, "scale");
        let _ = engine.change_selection_stroke_colors(Color::WHITE);
        let _ = engine.invert_selection_colors();
        assert_tree_is_exact(&engine, "colors");
        let _ = engine.duplicate_selection();
        assert_tree_is_exact(&engine, "duplicate");
        let content = engine.store.fetch_stroke_content(&keys);
        let _ = engine.insert_stroke_content(
            content,
            Vector2::new(100.0, 100.0),
            ImageSizeOption::RespectOriginalSize,
        );
        assert_tree_is_exact(&engine, "paste");

        let _ = engine.insert_text("some text".to_string(), Some(Vector2::new(10.0, 300.0)));
        assert_tree_is_exact(&engine, "text");
        let _ = engine.text_selection_change_style(|style| style.font_size = 60.0);
        assert_tree_is_exact(&engine, "text style");

        let target = engine.store.stroke_components[keys[0]].bounds();
        let (split, _) = engine.store.split_colliding_strokes(
            p2d::bounding_volume::Aabb::from_half_extents(
                target.center(),
                Vector2::new(5.0, target.extents()[1]),
            ),
            engine.camera.viewport(),
        );
        assert!(!split.is_empty(), "nothing split");
        assert_tree_is_exact(&engine, "split erase");

        let _ = engine.undo(Instant::now());
        assert_tree_is_exact(&engine, "undo");
        let _ = engine.redo(Instant::now());
        assert_tree_is_exact(&engine, "redo");
    }

    #[test]
    fn tree_bounds_follow_random_edits() {
        let mut engine = Engine::default();
        let _rx = engine.take_engine_tasks_rx().unwrap();
        let _ = engine.camera_set_size(Vector2::new(1000.0, 1000.0));
        let strokes = (0..300)
            .map(|i| (line(10.0 + 3.0 * i as f64), None))
            .collect();
        let _ = engine.import_generated_content(strokes, false);

        let mut state = 0x2545_F491_4F6C_DD1D_u64;
        let mut random = move |n: usize| {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            (state % n as u64) as usize
        };

        for step in 0..600 {
            let mut keys = engine.store.stroke_keys_unordered();
            // A few, or most of them, to take both ways of updating the tree.
            let keep = [1, 5, 100, 1000][random(4)];
            while keys.len() > keep {
                keys.swap_remove(random(keys.len()));
            }
            let point = Vector2::new(random(400) as f64, random(900) as f64);
            let erased = p2d::bounding_volume::Aabb::from_half_extents(point, Vector2::splat(6.0));
            let viewport = engine.camera.viewport();

            let op = random(15);
            match op {
                0 => engine.store.translate_strokes(&keys, point * 0.1),
                1 => engine.store.rotate_strokes(&keys, 0.3, point),
                2 => engine
                    .store
                    .scale_strokes_with_pivot(&keys, Vector2::new(1.1, 0.9), point),
                3 => {
                    engine.store.set_selected_keys(&keys, true);
                    let _ = engine.duplicate_selection();
                    let _ = engine.deselect_all_strokes();
                }
                4 => {
                    let content = engine
                        .store
                        .fetch_stroke_content(&keys[..keys.len().min(20)]);
                    let _ = engine.insert_stroke_content(
                        content,
                        point,
                        ImageSizeOption::RespectOriginalSize,
                    );
                }
                5 => {
                    let _ = engine.store.split_colliding_strokes(erased, viewport);
                }
                6 => {
                    let _ = engine.store.trash_colliding_strokes(erased, viewport);
                }
                7 => engine.store.set_trashed_keys(&keys, true),
                8 => engine.store.update_geometry_for_strokes(&keys),
                9 => {
                    let _ = engine.store.insert_stroke(line(point.y), None);
                }
                10 => {
                    let _ = engine.undo(Instant::now());
                }
                11 => {
                    let _ = engine.redo(Instant::now());
                }
                12 => {
                    let offset = point * 0.1 - Vector2::splat(20.0);
                    let movement = kurbo::Affine::translate((offset.x, offset.y));
                    engine
                        .store
                        .drag_strokes(&keys, movement, |stroke| stroke.translate(offset));
                }
                13 => {
                    let movement = kurbo::Affine::rotate_about(0.4, (point.x, point.y));
                    engine
                        .store
                        .drag_strokes(&keys, movement, |stroke| stroke.rotate(0.4, point));
                }
                _ => {
                    let _ = engine.store.change_stroke_colors(&keys, Color::WHITE);
                }
            }
            if random(3) == 0 {
                let _ = engine.record(Instant::now());
            }
            let after = format!("step {step}, operation {op}");
            assert_tree_is_exact(&engine, &after);
            let area = p2d::bounding_volume::Aabb::from_half_extents(point, Vector2::splat(90.0));
            assert_queries_are_exact(&engine, area, &after);
        }
    }
}
