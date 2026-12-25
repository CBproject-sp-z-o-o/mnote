// Imports
use super::chrono_comp::StrokeLayer;
use super::render_comp::RenderCompState;
use super::{StrokeKey, edit_pool};
use crate::engine::{LayeredStroke, StrokeContent};
use crate::strokes::{Content, Stroke};
use crate::{StrokeStore, WidgetFlags};
use geo::intersects::Intersects;
use geo::prelude::Contains;
use p2d::bounding_volume::{Aabb, BoundingVolume};
use p2d::math::Vector2;
use rayon::iter::{IntoParallelIterator, IntoParallelRefMutIterator, ParallelIterator};
use rnote_compose::Color;
use rnote_compose::Transformable;
use rnote_compose::penpath::Element;
use rnote_compose::shapes::Shapeable;
use slotmap::SecondaryMap;
use std::sync::Arc;

/// Fewer strokes than this are not worth handing to other threads.
const PARALLEL_MIN_STROKES: usize = 64;

/// Systems that are related to the stroke components.
/// Undo a change which moved or grew a stroke so far that it would no longer be shown.
fn keep_drawable(stroke: &mut Stroke, before: &Stroke) {
    if !stroke.is_drawable() && before.is_drawable() {
        *stroke = before.clone();
    }
}

impl StrokeStore {
    /// Gets a immutable reference to a stroke.
    pub(crate) fn get_stroke_ref(&self, key: StrokeKey) -> Option<&Stroke> {
        self.stroke_components.get(key).map(|stroke| &**stroke)
    }

    /// Grows with every change that can affect the shape of a stroke.
    pub(crate) fn geometry_revision(&self) -> u64 {
        self.geometry_revision
    }

    /// Gets a mutable reference to a stroke.
    pub(crate) fn get_stroke_mut(&mut self, key: StrokeKey) -> Option<&mut Stroke> {
        self.geometry_revision += 1;
        Arc::make_mut(&mut self.stroke_components)
            .get_mut(key)
            .map(Arc::make_mut)
    }

    /// Gets the stroke by cloning the Arc that is wrapped around it.
    #[allow(unused)]
    pub(crate) fn get_stroke_arc(&self, key: StrokeKey) -> Option<Arc<Stroke>> {
        self.stroke_components.get(key).cloned()
    }

    /// Gets immutable references to the strokes.
    pub(crate) fn get_strokes_ref(&self, keys: &[StrokeKey]) -> Vec<&Stroke> {
        keys.iter()
            .filter_map(|&key| self.stroke_components.get(key).map(|stroke| &**stroke))
            .collect()
    }

    /// Gets the strokes by cloning the Arc's that are wrapped around them.
    #[allow(unused)]
    pub(crate) fn get_strokes_arc(&self, keys: &[StrokeKey]) -> Vec<Arc<Stroke>> {
        keys.iter()
            .filter_map(|&key| self.stroke_components.get(key).cloned())
            .collect()
    }

    #[allow(unused)]
    pub(crate) fn keys_unordered_intersecting_bounds(&self, bounds: Aabb) -> Vec<StrokeKey> {
        let mut keys = self.key_tree.keys_intersecting_bounds(bounds);
        self.check_floating(&mut keys, |stroke| stroke.bounds().intersects(&bounds));
        keys
    }

    pub(crate) fn keys_unordered_in_bounds(&self, bounds: Aabb) -> Vec<StrokeKey> {
        let mut keys = self.key_tree.keys_in_bounds(bounds);
        self.check_floating(&mut keys, |stroke| bounds.contains(&stroke.bounds()));
        keys
    }

    /// Replace the floating keys in a result of the R-tree with those whose strokes match.
    fn check_floating(&self, keys: &mut Vec<StrokeKey>, matches: impl Fn(&Stroke) -> bool) {
        if self.key_tree.floating_keys().next().is_none() {
            return;
        }
        keys.retain(|&key| !self.key_tree.is_floating(key));
        keys.extend(self.key_tree.floating_keys().filter(|&key| {
            self.stroke_components
                .get(key)
                .is_some_and(|stroke| matches(stroke))
        }));
    }

    /// The keys that may intersect the bounds, without computing the bounds of floating strokes.
    /// For what is shown while dragging.
    pub(crate) fn keys_approx_intersecting_bounds(&self, bounds: Aabb) -> Vec<StrokeKey> {
        let mut keys = self.key_tree.keys_intersecting_bounds(bounds);
        if self.key_tree.floating_keys().next().is_some() {
            keys.retain(|&key| !self.key_tree.is_floating(key));
            keys.extend(self.key_tree.floating_keys().filter(|&key| {
                self.key_tree
                    .approx_bounds_of(key)
                    .is_some_and(|b| b.intersects(&bounds))
            }));
        }
        keys
    }

    /// [Self::stroke_keys_as_rendered_intersecting_bounds] with the accuracy of
    /// [Self::keys_approx_intersecting_bounds].
    pub(crate) fn stroke_keys_as_rendered_approx(&self, bounds: Aabb) -> Vec<StrokeKey> {
        let mut keys = self.keys_approx_intersecting_bounds(bounds);
        self.sort_keys_chrono(&mut keys);
        keys.retain(|&key| self.editable(key));
        keys
    }

    /// Neither trashed nor undrawable.
    fn editable(&self, key: StrokeKey) -> bool {
        !self.trashed(key).unwrap_or(false) && !self.undrawable.contains(&key)
    }

    /// All stroke keys that are not trashed, unordered.
    pub(crate) fn stroke_keys_unordered(&self) -> Vec<StrokeKey> {
        self.stroke_components
            .keys()
            .filter(|&key| self.editable(key))
            .collect()
    }

    /// Storke keys in the order that they should be rendered.
    pub(crate) fn stroke_keys_as_rendered(&self) -> Vec<StrokeKey> {
        self.keys_sorted_chrono()
            .into_iter()
            .filter(|&key| self.editable(key))
            .collect::<Vec<StrokeKey>>()
    }

    /// Stroke keys intersecting the given bounds, in the order that they should be rendered.
    pub(crate) fn stroke_keys_as_rendered_intersecting_bounds(
        &self,
        bounds: Aabb,
    ) -> Vec<StrokeKey> {
        self.keys_sorted_chrono_intersecting_bounds(bounds)
            .into_iter()
            .filter(|&key| self.editable(key))
            .collect::<Vec<StrokeKey>>()
    }

    /// Stroke keys contained in the given bounds, in the order that they should be rendered.
    pub(crate) fn stroke_keys_as_rendered_in_bounds(&self, bounds: Aabb) -> Vec<StrokeKey> {
        self.keys_sorted_chrono_in_bounds(bounds)
            .into_iter()
            .filter(|&key| self.editable(key))
            .collect::<Vec<StrokeKey>>()
    }

    /// Stroke keys intersecting the given bounds, in the order that they should be rendered.
    /// partitioned into layers that need special handling during rendering.
    ///
    /// Returns a tuple of `(regular layer keys, highlighter layer keys)`.
    #[allow(unused)]
    pub(crate) fn stroke_keys_as_rendered_intersecting_bounds_partitioned(
        &self,
        bounds: Aabb,
    ) -> (Vec<StrokeKey>, Vec<StrokeKey>) {
        self.stroke_keys_as_rendered_intersecting_bounds(bounds)
            .into_iter()
            .partition(|key| {
                self.chrono_components
                    .get(*key)
                    .map(|chrono_comp| chrono_comp.layer)
                    .unwrap_or_default()
                    != StrokeLayer::Highlighter
            })
    }

    /// Clone the strokes for the given keys.
    #[allow(unused)]
    pub(crate) fn clone_strokes(&self, keys: &[StrokeKey]) -> Vec<Stroke> {
        keys.iter()
            .filter_map(|&key| Some((**self.stroke_components.get(key)?).clone()))
            .collect::<Vec<Stroke>>()
    }

    /// Runs `f` on the strokes of the given keys, many of them in parallel.
    ///
    /// Does not touch the R-tree or the renderings.
    fn edit_strokes<T: Send>(
        &mut self,
        keys: &[StrokeKey],
        f: impl Fn(&mut Stroke) -> T + Sync,
    ) -> Vec<(StrokeKey, T)> {
        self.edit_strokes_keyed(keys, |_, stroke| f(stroke))
    }

    fn edit_strokes_keyed<T: Send>(
        &mut self,
        keys: &[StrokeKey],
        f: impl Fn(StrokeKey, &mut Stroke) -> T + Sync,
    ) -> Vec<(StrokeKey, T)> {
        if keys.len() < PARALLEL_MIN_STROKES {
            return keys
                .iter()
                .filter_map(|&key| Some((key, f(key, self.get_stroke_mut(key)?))))
                .collect();
        }

        self.geometry_revision += 1;
        let wanted: SecondaryMap<StrokeKey, ()> = keys.iter().map(|&key| (key, ())).collect();
        let mut strokes: Vec<(StrokeKey, &mut Arc<Stroke>)> =
            Arc::make_mut(&mut self.stroke_components)
                .iter_mut()
                .filter(|(key, _)| wanted.contains_key(*key))
                .collect();

        edit_pool().install(|| {
            strokes
                .par_iter_mut()
                .map(|(key, stroke)| (*key, f(*key, Arc::make_mut(stroke))))
                .collect()
        })
    }

    /// Changes the geometry of the strokes and keeps the R-tree up to date.
    fn transform_strokes(&mut self, keys: &[StrokeKey], f: impl Fn(&mut Stroke) + Sync) {
        let bounds = self.edit_strokes(keys, |stroke| {
            f(stroke);
            stroke.bounds()
        });
        self.key_tree.update_with_keys(bounds);
    }

    /// [Self::transform_strokes] for moving and resizing, which must not push strokes out of what
    /// can be drawn.
    fn move_strokes(&mut self, keys: &[StrokeKey], f: impl Fn(&mut Stroke) + Sync) {
        self.transform_strokes(keys, |stroke| {
            let before = stroke.clone();
            f(stroke);
            keep_drawable(stroke, &before);
        });
    }

    /// Prepare moving the strokes many times in a row with [Self::drag_strokes]. Returns them as
    /// they are now.
    ///
    /// Copies the strokes that the history shares, so that the first move does not have to.
    pub(crate) fn begin_drag(&mut self, keys: &[StrokeKey]) -> Vec<(StrokeKey, Arc<Stroke>)> {
        let originals = keys
            .iter()
            .filter_map(|&key| Some((key, Arc::clone(self.stroke_components.get(key)?))))
            .collect();
        self.edit_strokes(keys, |_| ());
        originals
    }

    /// Move the strokes by `f`, which `movement` describes. Their geometry is current after this,
    /// but the R-tree is only updated by [Self::update_geometry_for_strokes], the queries account
    /// for that.
    pub(crate) fn drag_strokes(
        &mut self,
        keys: &[StrokeKey],
        movement: kurbo::Affine,
        f: impl Fn(&mut Stroke) + Sync,
    ) {
        self.edit_strokes(keys, f);
        self.key_tree.float(keys, movement);
    }

    /// Set the strokes to their state in `originals` changed by `f`, so that the rounding errors
    /// of the single moves of a drag do not remain.
    ///
    /// The strokes then need to update their geometry and rendering.
    pub(crate) fn replace_with_moved(
        &mut self,
        originals: &[(StrokeKey, Arc<Stroke>)],
        f: impl Fn(&mut Stroke) + Sync,
    ) {
        let keys: Vec<StrokeKey> = originals.iter().map(|(key, _)| *key).collect();
        let originals: SecondaryMap<StrokeKey, &Arc<Stroke>> = originals
            .iter()
            .map(|(key, stroke)| (*key, stroke))
            .collect();
        self.edit_strokes_keyed(&keys, |key, stroke| {
            if let Some(original) = originals.get(key) {
                *stroke = (***original).clone();
                f(stroke);
                keep_drawable(stroke, original);
            }
        });
    }

    /// Updates the stroke geometry.
    ///
    /// The stroke then needs to update its rendering.
    pub(crate) fn update_geometry_for_stroke(&mut self, key: StrokeKey) {
        self.update_geometry_for_strokes(&[key]);
    }

    /// Updates the strokes geometries.
    ///
    /// The strokes then need to update their rendering.
    pub(crate) fn update_geometry_for_strokes(&mut self, keys: &[StrokeKey]) {
        self.transform_strokes(keys, |stroke| stroke.update_geometry());
        self.set_rendering_dirty_for_strokes(keys);
    }

    /// The bounds enclosing all strokes that are not trashed.
    ///
    /// Reads the bounds cached in the R-tree, because computing them for every stroke of a large
    /// document takes longer than a frame, and this runs at every pen up.
    pub(crate) fn content_bounds(&self) -> Option<Aabb> {
        self.key_tree
            .iter()
            .filter(|&(key, _)| self.editable(key))
            .filter_map(|(key, bounds)| {
                if self.key_tree.is_floating(key) {
                    self.stroke_bounds(key)
                } else {
                    Some(bounds)
                }
            })
            .reduce(|a, b| a.merged(&b))
    }

    /// Calculate the height needed to fit all strokes.
    pub(crate) fn calc_height(&self) -> f64 {
        self.content_bounds()
            .map(|b| b.maxs[1].max(0.0) - b.mins[1].min(0.0))
            .unwrap_or(0.0)
    }

    /// Calculate the width needed to fit all strokes.
    #[allow(unused)]
    pub(crate) fn calc_width(&self) -> f64 {
        self.content_bounds()
            .map(|b| b.maxs[0].max(0.0) - b.mins[0].min(0.0))
            .unwrap_or(0.0)
    }

    /// The bounds of a stroke, without computing them again.
    pub(crate) fn stroke_bounds(&self, key: StrokeKey) -> Option<Aabb> {
        if self.key_tree.is_floating(key) {
            return Some(self.stroke_components.get(key)?.bounds());
        }
        self.key_tree.bounds_of(key)
    }

    /// The enclosing bounds of the keys, approximate and quick for floating strokes.
    pub(crate) fn approx_bounds_for_strokes(&self, keys: &[StrokeKey]) -> Option<Aabb> {
        keys.iter()
            .filter_map(|&key| self.key_tree.approx_bounds_of(key))
            .reduce(|a, b| a.merged(&b))
    }

    /// Generate the enclosing bounds for the given keys.
    pub(crate) fn bounds_for_strokes(&self, keys: &[StrokeKey]) -> Option<Aabb> {
        keys.iter()
            .filter_map(|&key| self.stroke_bounds(key))
            .reduce(|a, b| a.merged(&b))
    }

    /// Collect all stroke bounds for the given keys.
    pub(crate) fn strokes_bounds(&self, keys: &[StrokeKey]) -> Vec<Aabb> {
        keys.iter()
            .filter_map(|&key| self.stroke_bounds(key))
            .collect::<Vec<Aabb>>()
    }

    /// Translate the strokes by the offset.
    ///
    /// The strokes then need to update their geometry and rendering.
    pub(crate) fn translate_strokes(&mut self, keys: &[StrokeKey], offset: Vector2) {
        self.move_strokes(keys, |stroke| stroke.translate(offset));
    }

    /// Translate the stroke rendering images.
    ///
    /// The strokes then need to update their rendering.
    pub(crate) fn translate_strokes_images(&mut self, keys: &[StrokeKey], offset: Vector2) {
        keys.iter().for_each(|&key| {
            if let Some(render_comp) = self.render_components.get_mut(key) {
                for image in render_comp.images.iter_mut() {
                    image.translate(offset);
                }
                // A running task renders the old position.
                if render_comp.state == RenderCompState::BusyRenderingInTask {
                    render_comp.set_dirty();
                }
            }
        });
    }

    /// Rotate the stroke by the given angle (in radians) around the center.
    ///
    /// Strokes then need to update their rendering.
    #[cfg(test)]
    pub(crate) fn rotate_strokes(&mut self, keys: &[StrokeKey], angle: f64, center: Vector2) {
        self.move_strokes(keys, |stroke| stroke.rotate(angle, center));
    }

    /// Scale the strokes with a pivot as the scaling origin.
    ///
    /// The strokes then need to update their rendering.
    #[cfg(test)]
    pub(crate) fn scale_strokes_with_pivot(
        &mut self,
        keys: &[StrokeKey],
        scale: Vector2,
        pivot: Vector2,
    ) {
        self.move_strokes(keys, |stroke| {
            stroke.translate(-pivot);
            stroke.scale(scale);
            stroke.translate(pivot);
        });
    }

    fn set_rendering_dirty_where(&mut self, changed: Vec<(StrokeKey, bool)>) {
        for (key, _) in changed.into_iter().filter(|(_, changed)| *changed) {
            self.set_rendering_dirty(key);
        }
    }

    /// Change the stroke and text color for the given keys.
    ///
    /// The strokes then need to update their rendering.
    pub(crate) fn change_stroke_colors(&mut self, keys: &[StrokeKey], color: Color) -> WidgetFlags {
        let mut widget_flags = WidgetFlags::default();

        if keys.is_empty() {
            return widget_flags;
        }

        let changed = self.edit_strokes(keys, |stroke| match stroke {
            Stroke::BrushStroke(brush_stroke) => {
                brush_stroke.style.set_stroke_color(color);
                true
            }
            Stroke::ShapeStroke(shape_stroke) => {
                shape_stroke.style.set_stroke_color(color);
                true
            }
            Stroke::TextStroke(text_stroke) => {
                text_stroke.text_style.color = color;
                true
            }
            _ => false,
        });
        self.set_rendering_dirty_where(changed);

        widget_flags.redraw = true;
        widget_flags.store_modified = true;

        widget_flags
    }

    /// Invert the stroke, text and fill color of the given keys.
    ///
    /// Strokes then need to update their rendering.
    pub fn invert_color_brightness(&mut self, keys: &[StrokeKey]) -> WidgetFlags {
        let mut widget_flags = WidgetFlags::default();

        if keys.is_empty() {
            return widget_flags;
        }

        let changed = self.edit_strokes(keys, |stroke| stroke.set_to_inverted_brightness_color());
        self.set_rendering_dirty_where(changed);

        widget_flags.redraw = true;
        widget_flags.store_modified = true;

        widget_flags
    }

    /// Change the fill color of the given keys.
    ///
    /// The strokes then need to update their rendering.
    pub(crate) fn change_fill_colors(&mut self, keys: &[StrokeKey], color: Color) -> WidgetFlags {
        let mut widget_flags = WidgetFlags::default();

        if keys.is_empty() {
            return widget_flags;
        }

        let changed = self.edit_strokes(keys, |stroke| match stroke {
            Stroke::BrushStroke(brush_stroke) => {
                brush_stroke.style.set_fill_color(color);
                true
            }
            Stroke::ShapeStroke(shape_stroke) => {
                shape_stroke.style.set_fill_color(color);
                true
            }
            _ => false,
        });
        self.set_rendering_dirty_where(changed);

        widget_flags.redraw = true;
        widget_flags.store_modified = true;

        widget_flags
    }

    /// Rotate the stroke rendering images.
    ///
    /// The strokes then need to update their rendering.
    pub(crate) fn rotate_strokes_images(
        &mut self,
        keys: &[StrokeKey],
        angle: f64,
        center: Vector2,
    ) {
        keys.iter().for_each(|&key| {
            if let Some(render_comp) = self.render_components.get_mut(key) {
                render_comp.set_dirty();

                for image in render_comp.images.iter_mut() {
                    image.rotate(angle, center);
                }
            }
        });
    }

    /// Scale the stroke rendering images.
    ///
    /// The strokes then need to update their rendering.
    pub(crate) fn scale_strokes_images(&mut self, keys: &[StrokeKey], scale: Vector2) {
        keys.iter().for_each(|&key| {
            if let Some(render_comp) = self.render_components.get_mut(key) {
                render_comp.set_dirty();

                for image in render_comp.images.iter_mut() {
                    image.scale(scale);
                }
            }
        });
    }

    /// Scale the stroke rendering images with a pivot.
    ///
    /// The strokes then need to update their rendering.
    pub(crate) fn scale_strokes_images_with_pivot(
        &mut self,
        strokes: &[StrokeKey],
        scale: Vector2,
        pivot: Vector2,
    ) {
        self.translate_strokes_images(strokes, -pivot);
        self.scale_strokes_images(strokes, scale);
        self.translate_strokes_images(strokes, pivot);
    }

    /// Return the keys for stroke whose hitboxes are contained in the given polygon path.
    pub(crate) fn strokes_hitboxes_contained_in_path_polygon(
        &mut self,
        path: &[Element],
        viewport: Aabb,
    ) -> Vec<StrokeKey> {
        let mut bounds = viewport;
        for p in path {
            bounds.take_point(p.pos);
        }

        let path_polygon = {
            let selector_path_points = path
                .iter()
                .map(|element| geo::Coord {
                    x: element.pos[0],
                    y: element.pos[1],
                })
                .collect::<Vec<geo::Coord<f64>>>();

            geo::Polygon::new(selector_path_points.into(), vec![])
        };

        self.keys_sorted_chrono_intersecting_bounds(bounds)
            .into_iter()
            .filter_map(|key| {
                // skip if stroke is trashed
                if self.trashed(key)? {
                    return None;
                }

                let stroke = self.stroke_components.get(key)?;
                let stroke_bounds = self.stroke_bounds(key)?;

                if path_polygon.contains(&crate::utils::p2d_aabb_to_geo_polygon(stroke_bounds)) {
                    return Some(key);
                } else if path_polygon
                    .intersects(&crate::utils::p2d_aabb_to_geo_polygon(stroke_bounds))
                {
                    for &hitbox_elem in stroke.hitboxes().iter() {
                        if !path_polygon
                            .contains(&crate::utils::p2d_aabb_to_geo_polygon(hitbox_elem))
                        {
                            return None;
                        }
                    }

                    return Some(key);
                }

                None
            })
            .collect()
    }

    /// Return the keys for strokes whose hitboxes intersect in the given path.
    pub(crate) fn strokes_hitboxes_intersect_path(
        &mut self,
        path: &[Element],
        viewport: Aabb,
    ) -> Vec<StrokeKey> {
        let mut bounds = viewport;
        for p in path {
            bounds.take_point(p.pos);
        }

        let path_linestring = {
            let selector_path_points = path
                .iter()
                .map(|element| geo::Coord {
                    x: element.pos[0],
                    y: element.pos[1],
                })
                .collect::<Vec<geo::Coord<f64>>>();

            geo::LineString::new(selector_path_points)
        };

        self.keys_sorted_chrono_intersecting_bounds(bounds)
            .into_iter()
            .filter_map(|key| {
                // skip if stroke is trashed
                if self.trashed(key)? {
                    return None;
                }

                let stroke = self.stroke_components.get(key)?;
                let stroke_bounds = self.stroke_bounds(key)?;

                if path_linestring.intersects(&crate::utils::p2d_aabb_to_geo_polygon(stroke_bounds))
                {
                    for &hitbox_elem in stroke.hitboxes().iter() {
                        if path_linestring
                            .intersects(&crate::utils::p2d_aabb_to_geo_polygon(hitbox_elem))
                        {
                            return Some(key);
                        }
                    }
                }

                None
            })
            .collect()
    }

    /// Return the keys for strokes whose hitboxes are contained in the given Aabb.
    pub(crate) fn strokes_hitboxes_contained_in_aabb(
        &mut self,
        aabb: Aabb,
        viewport: Aabb,
    ) -> Vec<StrokeKey> {
        self.keys_sorted_chrono_intersecting_bounds(viewport.merged(&aabb))
            .into_iter()
            .filter_map(|key| {
                // skip if stroke is trashed
                if self.trashed(key)? {
                    return None;
                }

                let stroke = self.stroke_components.get(key)?;
                let stroke_bounds = self.stroke_bounds(key)?;

                if aabb.contains(&stroke_bounds) {
                    return Some(key);
                } else if aabb.intersects(&stroke_bounds) {
                    for &hitbox_elem in stroke.hitboxes().iter() {
                        if !aabb.contains(&hitbox_elem) {
                            return None;
                        }
                    }

                    return Some(key);
                }

                None
            })
            .collect()
    }

    /// Return the keys for strokes where the given coord is inside at least one of their hitboxes.
    pub(crate) fn stroke_hitboxes_contain_coord(
        &self,
        viewport: Aabb,
        coord: Vector2,
    ) -> Vec<StrokeKey> {
        let mut bounds = viewport;
        bounds.take_point(coord);

        self.stroke_keys_as_rendered_intersecting_bounds(bounds)
            .into_iter()
            .filter(|&key| {
                if let Some(stroke) = self.stroke_components.get(key) {
                    stroke
                        .hitboxes()
                        .into_iter()
                        .any(|hitbox| hitbox.contains_local_point(coord))
                } else {
                    false
                }
            })
            .collect()
    }

    /// Return all keys below the given `y`.
    pub(crate) fn keys_below_y(&self, y: f64) -> Vec<StrokeKey> {
        self.stroke_components
            .keys()
            .filter(|&key| !self.undrawable.contains(&key))
            .filter(|&key| self.stroke_bounds(key).is_some_and(|b| b.mins[1] > y))
            .collect::<Vec<StrokeKey>>()
    }

    pub(crate) fn keys_between(
        &self,
        y_start: f64,
        y_end: f64,
        x_lims: (f64, f64),
        limit_movement_vertical_border: bool,
        limit_movement_horizontal_border: bool,
    ) -> Vec<StrokeKey> {
        let mut keys = self.keys_unordered_intersecting_bounds(Aabb::new(
            Vector2::new(
                if limit_movement_vertical_border {
                    x_lims.0
                } else {
                    f64::NEG_INFINITY
                },
                y_start,
            ),
            Vector2::new(
                if limit_movement_vertical_border {
                    x_lims.1
                } else {
                    f64::INFINITY
                },
                if limit_movement_horizontal_border {
                    y_end
                } else {
                    f64::INFINITY
                },
            ),
        ));
        keys.retain(|key| !self.undrawable.contains(key));
        keys
    }

    pub(crate) fn fetch_stroke_content(&self, keys: &[StrokeKey]) -> StrokeContent {
        let strokes = keys
            .iter()
            .filter_map(|&key| {
                let stroke = self.stroke_components.get(key).cloned()?;
                let layer = self
                    .chrono_components
                    .get(key)
                    .map(|chrono_comp| chrono_comp.layer)
                    .unwrap_or_else(|| stroke.extract_default_layer());

                Some(LayeredStroke { stroke, layer })
            })
            .collect::<Vec<LayeredStroke>>();

        StrokeContent::default().with_strokes(strokes)
    }

    /// Cut the strokes for the given keys and return them as stroke content.
    pub(crate) fn cut_stroke_content(&mut self, keys: &[StrokeKey]) -> StrokeContent {
        for &key in keys {
            self.set_selected(key, false);
            self.set_trashed(key, true);
        }

        let strokes = keys
            .iter()
            .filter_map(|&key| {
                let stroke = self.stroke_components.get(key).cloned()?;
                let layer = self
                    .chrono_components
                    .get(key)
                    .map(|chrono_comp| chrono_comp.layer)
                    .unwrap_or_else(|| stroke.extract_default_layer());

                Some(LayeredStroke { stroke, layer })
            })
            .collect::<Vec<LayeredStroke>>();

        StrokeContent::default().with_strokes(strokes)
    }

    /// Paste the clipboard content as a selection.
    ///
    /// Returns the keys for the inserted strokes.
    ///
    /// The inserted strokes then need to update their geometry and rendering.
    pub(crate) fn insert_stroke_content(
        &mut self,
        clipboard_content: StrokeContent,
        ratio: f64,
        pos: Vector2,
    ) -> Vec<StrokeKey> {
        if clipboard_content.strokes.is_empty() {
            return vec![];
        }

        let clipboard_bounds = clipboard_content
            .strokes
            .iter()
            .fold(Aabb::new_invalid(), |acc, s| acc.merged(&s.stroke.bounds()));

        // Everything is done to the strokes before they go into the store, so that each enters
        // the R-tree and the chronological order once.
        let prepared = edit_pool().install(|| {
            clipboard_content
                .strokes
                .into_par_iter()
                .map(|LayeredStroke { stroke, layer }| {
                    let offset = stroke.bounds().mins - clipboard_bounds.mins;
                    let mut stroke = (*stroke).clone();

                    // position strokes without resizing
                    stroke.set_pos(pos);
                    stroke.translate(offset);

                    // apply a rescale around a pivot
                    stroke.translate(-pos);
                    stroke.scale(Vector2::new(ratio, ratio));
                    stroke.translate(pos);
                    (stroke, layer)
                })
                .collect::<Vec<_>>()
        });

        let keys = prepared
            .into_iter()
            .map(|(stroke, layer)| {
                let key = self.insert_stroke_unindexed(stroke, Some(layer));
                self.set_selected(key, true);
                key
            })
            .collect::<Vec<StrokeKey>>();
        self.index_strokes(&keys);
        keys
    }
}
