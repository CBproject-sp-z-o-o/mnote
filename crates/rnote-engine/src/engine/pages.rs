//! Which pages of a document have content.

// Imports
use p2d::bounding_volume::Aabb;
use p2d::math::Vector2;
use rnote_compose::SplitOrder;
use rnote_compose::ext::SPLIT_ALIGNED_MAX;
use std::collections::BTreeSet;

/// The pages of size `page` within `doc` that one of `contents` overlaps by more than `tolerance`,
/// in `order`.
///
/// The work depends on the pages that are covered by content, not on the size of the document:
/// coordinates from a file can be anything.
pub(super) fn pages_with_content(
    doc: Aabb,
    page: Vector2,
    contents: &[Aabb],
    tolerance: f64,
    order: SplitOrder,
) -> Vec<Aabb> {
    // Pages this small cannot be overlapped by more than the tolerance.
    if !(page.x > tolerance && page.y > tolerance) {
        return vec![];
    }
    let (outer, inner) = match order {
        SplitOrder::RowMajor => (1, 0),
        SplitOrder::ColumnMajor => (0, 1),
    };

    // The indices of the pages along an axis.
    let range = |content: &Aabb, axis: usize| -> Option<(i64, i64)> {
        const LIMIT: f64 = 1e15;
        let (min, max, size) = (content.mins[axis], content.maxs[axis], page[axis]);
        let index = |value: f64| value.clamp(-LIMIT, LIMIT) as i64;
        let overlaps = |i: i64| {
            let start = i as f64 * size;
            max.min(start + size) - min.max(start) > tolerance
        };
        let mut first = index((min / size).floor()).max(index((doc.mins[axis] / size).floor()));
        let mut last = index((max / size).floor()).min(index((doc.maxs[axis] / size).ceil()) - 1);
        // Only the pages at the ends can be overlapped too little.
        while first <= last && !overlaps(first) {
            first += 1;
        }
        while first <= last && !overlaps(last) {
            last -= 1;
        }
        (first <= last).then_some((first, last))
    };

    let mut covered = contents
        .iter()
        .filter_map(|content| Some((range(content, outer)?, range(content, inner)?)))
        .collect::<Vec<_>>();
    // Small content first, so that a runaway stroke does not crowd out the pages of the others.
    covered.sort_by_key(|((o0, o1), (i0, i1))| (o1 - o0 + 1).saturating_mul(i1 - i0 + 1));

    let mut pages = BTreeSet::new();
    'contents: for ((o0, o1), (i0, i1)) in covered {
        for o in o0..=o1 {
            for i in i0..=i1 {
                pages.insert((o, i));
                if pages.len() >= SPLIT_ALIGNED_MAX {
                    break 'contents;
                }
            }
        }
    }

    pages
        .into_iter()
        .map(|(o, i)| {
            let mut mins = Vector2::ZERO;
            mins[outer] = o as f64 * page[outer];
            mins[inner] = i as f64 * page[inner];
            Aabb::new(mins, mins + page)
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use rnote_compose::ext::AabbExt;

    #[test]
    fn same_pages_as_splitting_the_document() {
        let page = Vector2::new(100.0, 140.0);
        let doc = Aabb::new(Vector2::new(-250.0, 0.0), Vector2::new(420.0, 900.0));
        let contents = [
            Aabb::new(Vector2::new(-240.0, 10.0), Vector2::new(-120.0, 30.0)),
            Aabb::new(Vector2::new(99.5, 139.5), Vector2::new(100.4, 300.0)),
            Aabb::new(Vector2::new(300.0, 700.0), Vector2::new(900.0, 2000.0)),
            Aabb::new(Vector2::new(200.0, 280.0), Vector2::new(200.0, 400.0)),
        ];

        for order in [SplitOrder::RowMajor, SplitOrder::ColumnMajor] {
            let expected = doc
                .split_extended_origin_aligned(page, order)
                .into_iter()
                .filter(|p| contents.iter().any(|c| c.intersects_w_tolerance(p, 1.0)))
                .collect::<Vec<_>>();
            assert_eq!(
                pages_with_content(doc, page, &contents, 1.0, order),
                expected
            );
        }
    }

    #[test]
    fn huge_content_stays_bounded() {
        for far in [1e12, 1e300, f64::MAX] {
            let doc = Aabb::new(Vector2::ZERO, Vector2::splat(far));
            let small = Aabb::new(Vector2::splat(10.0), Vector2::splat(20.0));
            let pages = pages_with_content(
                doc,
                Vector2::new(100.0, 140.0),
                &[doc, small],
                1.0,
                SplitOrder::RowMajor,
            );
            assert_eq!(pages.len(), SPLIT_ALIGNED_MAX);
            assert_eq!(pages[0].mins, Vector2::ZERO);
        }
    }
}
