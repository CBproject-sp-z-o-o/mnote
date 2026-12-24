// Imports
use super::StrokeKey;
use p2d::bounding_volume::{Aabb, BoundingVolume};
use rstar::primitives::GeomWithData;
use slotmap::SecondaryMap;

/// The rtree object that holds the bounds and [StrokeKey].
type KeyTreeObject = GeomWithData<rstar::primitives::Rectangle<[f64; 2]>, StrokeKey>;

#[derive(Debug, Default)]
/// A Rtree with [StrokeKey]'s as associated data.
///
/// Used for faster spatial queries.
pub(super) struct KeyTree {
    tree: rstar::RTree<KeyTreeObject, rstar::DefaultParams>,
    /// The bounds of each key as they are in the tree. Finding an object in the tree
    /// by its key alone would visit every node.
    bounds: SecondaryMap<StrokeKey, Aabb>,
    /// Keys whose strokes were moved without updating the tree, because doing that on every move
    /// of a large selection takes longer than a frame. Their entries are outdated. Maps to the
    /// movement since the entry was made, which gives approximate bounds.
    floating: SecondaryMap<StrokeKey, kurbo::Affine>,
}

impl KeyTree {
    /// Insert a new tree object with the given [StrokeKey] and bounds.
    pub(crate) fn insert_with_key(&mut self, key: StrokeKey, bounds: Aabb) {
        self.update_with_key(key, bounds);
    }

    /// Removes the [KeyTreeObject] for the given key.
    pub(crate) fn remove_with_key(&mut self, key: StrokeKey) -> Option<KeyTreeObject> {
        self.floating.remove(key);
        let bounds = self.bounds.remove(key)?;
        self.tree.remove(&new_keytree_object(key, bounds))
    }

    /// Update the Tree with new bounds for the given key.
    ///
    /// Has to be called when the geometry of the stroke has changed.
    pub(crate) fn update_with_key(&mut self, key: StrokeKey, new_bounds: Aabb) {
        self.remove_with_key(key);
        self.bounds.insert(key, new_bounds);
        self.tree.insert(new_keytree_object(key, new_bounds));
    }

    /// [Self::update_with_key] for many keys at once.
    pub(crate) fn update_with_keys(&mut self, new_bounds: Vec<(StrokeKey, Aabb)>) {
        // Above this share of the tree, building it anew is cheaper than moving objects one by one.
        if new_bounds.len() * 8 < self.tree.size() {
            for (key, bounds) in new_bounds {
                self.update_with_key(key, bounds);
            }
        } else {
            for (key, bounds) in new_bounds {
                self.floating.remove(key);
                self.bounds.insert(key, bounds);
            }
            self.bulk_load();
        }
    }

    /// The bounds of the given key.
    pub(crate) fn bounds_of(&self, key: StrokeKey) -> Option<Aabb> {
        self.bounds.get(key).copied()
    }

    /// The strokes of the keys were moved by `movement`, the tree is left as it is until
    /// [Self::update_with_keys].
    pub(crate) fn float(&mut self, keys: &[StrokeKey], movement: kurbo::Affine) {
        for &key in keys {
            if let Some(total) = self.floating.get_mut(key) {
                *total = movement * *total;
            } else if self.bounds.contains_key(key) {
                self.floating.insert(key, movement);
            }
        }
    }

    pub(crate) fn is_floating(&self, key: StrokeKey) -> bool {
        self.floating.contains_key(key)
    }

    pub(crate) fn floating_keys(&self) -> impl Iterator<Item = StrokeKey> {
        self.floating.keys()
    }

    /// [Self::bounds_of], for floating keys enclosing where the stroke is now, possibly larger
    /// than it after rotations.
    pub(crate) fn approx_bounds_of(&self, key: StrokeKey) -> Option<Aabb> {
        let bounds = self.bounds_of(key)?;
        let Some(movement) = self.floating.get(key) else {
            return Some(bounds);
        };
        let rect = movement.transform_rect_bbox(kurbo::Rect::new(
            bounds.mins[0],
            bounds.mins[1],
            bounds.maxs[0],
            bounds.maxs[1],
        ));
        Some(Aabb::new(
            p2d::math::Vector2::new(rect.x0, rect.y0),
            p2d::math::Vector2::new(rect.x1, rect.y1),
        ))
    }

    /// Grow the bounds of the given key to also contain `bounds`.
    pub(crate) fn extend_with_key(&mut self, key: StrokeKey, bounds: Aabb) {
        let Some(old) = self.bounds_of(key).filter(|_| !self.is_floating(key)) else {
            return;
        };
        let merged = old.merged(&bounds);
        if merged != old {
            self.update_with_key(key, merged);
        }
    }

    /// Return the keys that intersect with the given bounds.
    pub(crate) fn keys_intersecting_bounds(&self, bounds: Aabb) -> Vec<StrokeKey> {
        self.tree
            .locate_in_envelope_intersecting(rstar::AABB::from_corners(
                [bounds.mins[0], bounds.mins[1]],
                [bounds.maxs[0], bounds.maxs[1]],
            ))
            .map(|object| object.data)
            .collect()
    }

    /// Return the keys that are completely contained in the given bounds.
    pub(crate) fn keys_in_bounds(&self, bounds: Aabb) -> Vec<StrokeKey> {
        self.tree
            .locate_in_envelope(rstar::AABB::from_corners(
                [bounds.mins[0], bounds.mins[1]],
                [bounds.maxs[0], bounds.maxs[1]],
            ))
            .map(|object| object.data)
            .collect()
    }

    /// Get containing bounds for the supplied keys.
    pub(crate) fn iter(&self) -> impl Iterator<Item = (StrokeKey, Aabb)> {
        self.bounds.iter().map(|(key, &bounds)| (key, bounds))
    }

    /// Rebuild the entire rtree from the given Vec of (key, bounds).
    pub(crate) fn rebuild_from_vec(&mut self, strokes: Vec<(StrokeKey, Aabb)>) {
        self.bounds.clear();
        self.floating.clear();
        for (key, bounds) in strokes {
            self.bounds.insert(key, bounds);
        }
        self.bulk_load();
    }

    fn bulk_load(&mut self) {
        let objects = self
            .bounds
            .iter()
            .map(|(key, &bounds)| new_keytree_object(key, bounds))
            .collect();

        self.tree = rstar::RTree::bulk_load(objects);
    }

    ///  Clear the entire tree.
    pub(crate) fn clear(&mut self) {
        *self = Self::default()
    }
}

fn new_keytree_object(key: StrokeKey, bounds: Aabb) -> KeyTreeObject {
    KeyTreeObject::new(
        rstar::primitives::Rectangle::from_corners(
            [bounds.mins[0], bounds.mins[1]],
            [bounds.maxs[0], bounds.maxs[1]],
        ),
        key,
    )
}
