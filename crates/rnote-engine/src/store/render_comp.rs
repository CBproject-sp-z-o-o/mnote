// Imports
use super::chrono_comp::StrokeLayer;
use super::{Stroke, StrokeKey, StrokeStore};
use crate::Drawable;
use crate::Image;
use crate::engine::{EngineTask, EngineTaskSender};
use crate::strokes::Content;
use crate::strokes::content::GeneratedContentImages;
use p2d::bounding_volume::{Aabb, BoundingVolume};
use rnote_compose::ext::AabbExt;
use rnote_compose::shapes::Shapeable;
use std::collections::HashSet;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use tracing::error;

/// The tolerance where check between scale-factors are considered "equal".
pub(crate) const RENDER_IMAGE_SCALE_TOLERANCE: f64 = 0.01;
/// The factor for which the rendering for the current viewport is extended by.
/// For example:: 1.0 means the viewport is extended by its own extents on all sides.
///
/// Used when checking rendering for new zooms or a moved viewport.
/// There is a trade off: a larger value will consume more memory, a smaller value will mean more stuttering on zooms and when moving the view.
pub const VIEWPORT_EXTENTS_MARGIN_FACTOR: f64 = 0.4;

/// While drawing, this many appended images are merged into one, so that a long stroke does not
/// leave the host thousands of them to composite.
const LIVE_TAIL_MAX: usize = 32;

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum RenderCompState {
    Complete,
    ForViewport(Aabb),
    BusyRenderingInTask,
    Dirty,
}

impl Default for RenderCompState {
    fn default() -> Self {
        Self::Dirty
    }
}

#[derive(Debug, Clone, Default)]
pub struct RenderComponent {
    pub(super) state: RenderCompState,
    pub(super) images: Vec<Image>,
    /// Identifies the content that the running render task was started for. Unique across all
    /// components, so a result can't be mistaken for the one of another stroke in a reused slot.
    generation: u64,
    /// The image scale of the running render task.
    task_image_scale: f64,
    /// The number of images when the render task was started. Images appended since then
    /// are not part of its result.
    images_at_task_start: usize,
    /// The segment counts of the last `live_tail.len()` images, which were appended while drawing
    /// and are not yet merged.
    live_tail: Vec<usize>,
}

fn next_generation() -> u64 {
    static NEXT: AtomicU64 = AtomicU64::new(1);
    NEXT.fetch_add(1, Ordering::Relaxed)
}

fn same_image_scale(a: f64, b: f64) -> bool {
    (a - b).abs() < RENDER_IMAGE_SCALE_TOLERANCE
}

impl RenderComponent {
    /// The content or the surroundings changed. Running render tasks are now outdated.
    pub(super) fn set_dirty(&mut self) {
        self.state = RenderCompState::Dirty;
        self.generation = next_generation();
    }

    fn clear(&mut self) {
        self.images = vec![];
        self.live_tail.clear();
        self.set_dirty();
    }

    /// Whether a task for the current content at this scale is already running.
    fn is_busy_at(&self, image_scale: f64) -> bool {
        self.state == RenderCompState::BusyRenderingInTask
            && same_image_scale(self.task_image_scale, image_scale)
    }

    fn set_images(&mut self, images: GeneratedContentImages) {
        (self.images, self.state) = match images {
            GeneratedContentImages::Partial { images, viewport } => {
                (images, RenderCompState::ForViewport(viewport))
            }
            GeneratedContentImages::Full(images) => (images, RenderCompState::Complete),
        };
        self.live_tail.clear();
    }

    fn spawn_task(
        &mut self,
        tasks_tx: EngineTaskSender,
        key: StrokeKey,
        stroke: Arc<Stroke>,
        viewport: Aabb,
        image_scale: f64,
    ) {
        self.state = RenderCompState::BusyRenderingInTask;
        self.generation = next_generation();
        self.task_image_scale = image_scale;
        self.images_at_task_start = self.images.len();
        // Merging must not cross the start of the task.
        self.live_tail.clear();
        let generation = self.generation;

        rayon::spawn(move || match stroke.gen_images(viewport, image_scale) {
            Ok(images) => tasks_tx.send(EngineTask::UpdateStrokeWithImages {
                key,
                images,
                image_scale,
                generation,
            }),
            Err(e) => {
                error!("Generating images for stroke with key {key:?} failed, Err: {e:?}");
                tasks_tx.send(EngineTask::RenderingFailed { key, generation });
            }
        });
    }
}

/// What became of the result of a render task.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum RenderResult {
    Applied,
    /// The content changed since the task was started.
    Outdated,
    /// The result is for the current content, but the zoom changed. It has to be rendered again.
    WrongScale,
}

impl StrokeStore {
    /// Rebuild the slotmap with empty render components with the keys returned from the stroke components.
    pub(crate) fn rebuild_render_components_slotmap(&mut self) {
        self.render_components = slotmap::SecondaryMap::new();
        self.stroke_components.keys().for_each(|key| {
            self.render_components
                .insert(key, RenderComponent::default());
        });
    }

    /// Rebuild the render components slotmap while retaining the components for all currently stored strokes
    pub(crate) fn rebuild_retain_valid_keys_render_components(&mut self) {
        self.render_components
            .retain(|k, _| self.stroke_components.contains_key(k));
        self.stroke_components.keys().for_each(|k| {
            if !self.render_components.contains_key(k) {
                self.render_components.insert(k, RenderComponent::default());
            }
        });
    }

    /// The images and rendering state of a stroke.
    pub(crate) fn rendering(&self, key: StrokeKey) -> Option<(&[Image], RenderCompState)> {
        self.render_components
            .get(key)
            .map(|c| (c.images.as_slice(), c.state))
    }

    /// Ability if rendering is supported.
    #[allow(unused)]
    pub(crate) fn can_render(&self, key: StrokeKey) -> bool {
        self.render_components.get(key).is_some()
    }

    pub(crate) fn set_rendering_dirty(&mut self, key: StrokeKey) {
        if let Some(render_comp) = self.render_components.get_mut(key) {
            render_comp.set_dirty();
        }
    }

    /// Handle the result of a render task. `images` is None when rendering failed.
    pub(crate) fn finish_render_task(
        &mut self,
        key: StrokeKey,
        generation: u64,
        image_scale: f64,
        current_image_scale: f64,
        images: Option<GeneratedContentImages>,
    ) -> RenderResult {
        let Some(render_comp) = self.render_components.get_mut(key) else {
            return RenderResult::Outdated;
        };
        if render_comp.generation != generation
            || render_comp.state != RenderCompState::BusyRenderingInTask
        {
            return RenderResult::Outdated;
        }
        let Some(images) = images else {
            // Stays dirty, the next viewport update tries again.
            render_comp.set_dirty();
            return RenderResult::Applied;
        };
        if !same_image_scale(image_scale, current_image_scale) {
            render_comp.set_dirty();
            return RenderResult::WrongScale;
        }
        let appended_since = render_comp.images.split_off(
            render_comp
                .images_at_task_start
                .min(render_comp.images.len()),
        );
        let live_tail = std::mem::take(&mut render_comp.live_tail);
        render_comp.set_images(images);
        render_comp.images.extend(appended_since);
        render_comp.live_tail = live_tail;
        RenderResult::Applied
    }

    pub(crate) fn set_rendering_dirty_for_strokes(&mut self, keys: &[StrokeKey]) {
        keys.iter().for_each(|&key| self.set_rendering_dirty(key));
    }

    #[allow(unused)]
    pub(crate) fn holds_images(&self, key: StrokeKey) -> bool {
        self.render_components
            .get(key)
            .map(|s| !s.images.is_empty())
            .unwrap_or(false)
    }

    pub(crate) fn regenerate_rendering_for_stroke(
        &mut self,
        key: StrokeKey,
        viewport: Aabb,
        image_scale: f64,
    ) {
        if let Some(stroke) = self.stroke_components.get(key)
            && let Some(render_comp) = self.render_components.get_mut(key)
        {
            let viewport_extended =
                viewport.extend_by(viewport.extents() * VIEWPORT_EXTENTS_MARGIN_FACTOR);

            // a running task would replace the result with something older
            render_comp.set_dirty();
            match stroke.gen_images(viewport_extended, image_scale) {
                Ok(images) => render_comp.set_images(images),
                Err(e) => {
                    error!("Generating images for stroke with key {key:?} failed, Err: {e:?}");
                }
            }
        }
    }

    pub(crate) fn regenerate_rendering_for_strokes(
        &mut self,
        keys: &[StrokeKey],
        viewport: Aabb,
        image_scale: f64,
    ) {
        for &key in keys {
            self.regenerate_rendering_for_stroke(key, viewport, image_scale);
        }
    }

    pub(crate) fn regenerate_rendering_for_stroke_threaded(
        &mut self,
        tasks_tx: EngineTaskSender,
        key: StrokeKey,
        viewport: Aabb,
        image_scale: f64,
    ) {
        if let Some(stroke) = self.stroke_components.get(key)
            && let Some(render_comp) = self.render_components.get_mut(key)
            && !render_comp.is_busy_at(image_scale)
        {
            let viewport_extended =
                viewport.extend_by(viewport.extents() * VIEWPORT_EXTENTS_MARGIN_FACTOR);
            render_comp.spawn_task(
                tasks_tx,
                key,
                Arc::clone(stroke),
                viewport_extended,
                image_scale,
            );
        }
    }

    pub(crate) fn regenerate_rendering_for_strokes_threaded(
        &mut self,
        tasks_tx: EngineTaskSender,
        keys: &[StrokeKey],
        viewport: Aabb,
        image_scale: f64,
    ) {
        for &key in keys {
            self.regenerate_rendering_for_stroke_threaded(
                tasks_tx.clone(),
                key,
                viewport,
                image_scale,
            );
        }
    }

    /// Regenerate the rendering of all keys for the given viewport that need to be rerendered.
    pub(crate) fn regenerate_rendering_in_viewport_threaded(
        &mut self,
        tasks_tx: EngineTaskSender,
        force_regenerate: bool,
        viewport: Aabb,
        image_scale: f64,
    ) {
        let viewport_extended =
            viewport.extend_by(viewport.extents() * VIEWPORT_EXTENTS_MARGIN_FACTOR);

        // Trashed strokes stay in the tree, so they have to be filtered out.
        let keys: HashSet<StrokeKey> = self
            .key_tree
            .keys_intersecting_bounds(viewport_extended)
            .into_iter()
            .filter(|&key| !self.trashed(key).unwrap_or(false))
            .collect();

        // Drop the images of all strokes that are not in view.
        for (key, render_comp) in self.render_components.iter_mut() {
            if !keys.contains(&key) {
                render_comp.clear();
            }
        }

        for key in keys {
            if let Some(stroke) = self.stroke_components.get(key)
                && let Some(render_comp) = self.render_components.get_mut(key)
            {
                // only check if rerendering is not forced
                if !force_regenerate {
                    match render_comp.state {
                        RenderCompState::Complete => continue,
                        RenderCompState::BusyRenderingInTask => {
                            if render_comp.is_busy_at(image_scale) {
                                continue;
                            }
                        }
                        RenderCompState::ForViewport(old_viewport) => {
                            /// This factor is applied on top of the viewport extents margin factor,
                            /// so that rerendering is started a bit earlier to reaching
                            /// the edges of the viewport of the current rendered images.
                            const VIEWPORT_EXTENTS_MARGIN_RERENDER_THRESHOLD: f64 = 0.7;

                            if old_viewport.contains(
                                &(viewport.extend_by(
                                    viewport.extents()
                                        * VIEWPORT_EXTENTS_MARGIN_FACTOR
                                        * VIEWPORT_EXTENTS_MARGIN_RERENDER_THRESHOLD,
                                )),
                            ) {
                                continue;
                            }
                        }
                        RenderCompState::Dirty => {}
                    }
                }

                render_comp.spawn_task(
                    tasks_tx.clone(),
                    key,
                    Arc::clone(stroke),
                    viewport_extended,
                    image_scale,
                );
            }
        }
    }

    /// Clear all rendering for all strokes.
    pub(crate) fn clear_rendering(&mut self) {
        for (_key, render_comp) in self.render_components.iter_mut() {
            render_comp.clear();
        }
    }

    /// Generate images and appends them to the render component for the last segments of brushstrokes.
    ///
    /// For other strokes the rendering is regenerated completely.
    pub(crate) fn append_rendering_last_segments(
        &mut self,
        tasks_tx: EngineTaskSender,
        key: StrokeKey,
        n_last_segments: usize,
        viewport: Aabb,
        image_scale: f64,
    ) {
        if let Some(stroke) = self.stroke_components.get(key)
            && let Some(render_comp) = self.render_components.get_mut(key)
        {
            match stroke.as_ref() {
                Stroke::BrushStroke(brushstroke) => {
                    match brushstroke.gen_image_for_last_segments(n_last_segments, image_scale) {
                        Ok(Some(image)) => {
                            // The stroke grows, keep it findable while it is being drawn.
                            self.key_tree.extend_with_key(key, image.rectangle.bounds());
                            render_comp.images.push(image);
                            render_comp.live_tail.push(n_last_segments);

                            if render_comp.live_tail.len() >= LIVE_TAIL_MAX {
                                let multiply = self
                                    .chrono_components
                                    .get(key)
                                    .is_some_and(|c| c.layer == StrokeLayer::Highlighter);
                                match brushstroke.gen_image_for_segment_chunks(
                                    &render_comp.live_tail,
                                    multiply,
                                    image_scale,
                                ) {
                                    Ok(merged) => {
                                        let keep =
                                            render_comp.images.len() - render_comp.live_tail.len();
                                        render_comp.images.truncate(keep);
                                        render_comp.images.push(merged);
                                    }
                                    Err(e) => error!("Merging live ink images failed, Err: {e:?}"),
                                }
                                render_comp.live_tail.clear();
                            }
                        }

                        Ok(None) => render_comp.live_tail.clear(),
                        Err(e) => {
                            render_comp.live_tail.clear();
                            render_comp.set_dirty();
                            error!(
                                "Failed to generate image while appending last segments rendering, Err: {e:?}"
                            );
                        }
                    }
                }
                // regenerate everything for strokes that don't support generating svgs for the last added elements
                Stroke::ShapeStroke(_)
                | Stroke::TextStroke(_)
                | Stroke::VectorImage(_)
                | Stroke::BitmapImage(_) => {
                    self.regenerate_rendering_for_stroke_threaded(
                        tasks_tx,
                        key,
                        viewport,
                        image_scale,
                    );
                }
            }
        }
    }

    /// Replace the entire current rendering with the given new images.
    ///
    /// Also updates the render component state.
    pub(crate) fn replace_rendering_with_images(
        &mut self,
        key: StrokeKey,
        images: GeneratedContentImages,
    ) {
        if let Some(render_comp) = self.render_components.get_mut(key) {
            render_comp.generation = next_generation();
            render_comp.set_images(images);
        }
    }

    /// Appends the images to the render component of the stroke.
    ///
    /// Not modifying the render component state, that is the responsibility of the caller.
    pub(crate) fn append_rendering_images(
        &mut self,
        key: StrokeKey,
        images: GeneratedContentImages,
    ) {
        if let Some(render_comp) = self.render_components.get_mut(key) {
            match images {
                GeneratedContentImages::Partial {
                    mut images,
                    viewport: _,
                }
                | GeneratedContentImages::Full(mut images) => {
                    render_comp.images.append(&mut images);
                    render_comp.live_tail.clear();
                }
            }
        }
    }

    /// Draw the strokes for the given keys on the [piet::RenderContext].
    ///
    /// This always draws all strokes for the given keys, even trashed ones.
    #[allow(unused)]
    pub(crate) fn draw_keys_immediate(
        &self,
        keys: &[StrokeKey],
        piet_cx: &mut impl piet::RenderContext,
        image_scale: f64,
    ) -> anyhow::Result<()> {
        for &key in keys {
            if let Some(stroke) = self.stroke_components.get(key) {
                stroke.draw(piet_cx, image_scale)?;
            }
        }

        Ok(())
    }

    /// Draw all strokes intersecting the viewport on the [piet::RenderContext].
    ///
    /// Immediate without any cached images.
    #[allow(unused)]
    pub(crate) fn draw_strokes_immediate(
        &self,
        piet_cx: &mut impl piet::RenderContext,
        _doc_bounds: Aabb,
        viewport: Aabb,
        image_scale: f64,
    ) {
        for key in self.stroke_keys_as_rendered_intersecting_bounds(viewport) {
            if let Some(stroke) = self.stroke_components.get(key)
                && let Err(e) = stroke.draw(piet_cx, image_scale)
            {
                error!("Drawing stroke immediate on piet RenderContext failed , Err: {e:?}");
            }
        }
    }
}
