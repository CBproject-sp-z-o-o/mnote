//! Antialiasing-tolerant image comparison.

use image::{Rgb, RgbImage, RgbaImage};
use std::collections::HashMap;

#[derive(Debug, Clone, Copy)]
pub struct Options {
    /// Max per-channel difference (0-255) still counted as equal.
    pub tolerance: u8,
    /// A pixel also matches if the other image has a matching pixel this close (subpixel shifts).
    pub radius: u32,
}

impl Default for Options {
    fn default() -> Self {
        Self {
            tolerance: 32,
            radius: 1,
        }
    }
}

#[derive(Debug)]
pub struct Diff {
    pub differing: u64,
    pub total: u64,
    /// Pixels that are not the background (most common) color in either image.
    pub inked: u64,
    pub image: RgbImage,
}

impl Diff {
    pub fn percent(&self) -> f64 {
        100.0 * self.differing as f64 / self.total.max(1) as f64
    }
    pub fn percent_of_inked(&self) -> f64 {
        100.0 * self.differing as f64 / self.inked.max(1) as f64
    }
}

fn over_white(img: &RgbaImage) -> RgbImage {
    RgbImage::from_fn(img.width(), img.height(), |x, y| {
        let p = img.get_pixel(x, y).0;
        let a = p[3] as u32;
        Rgb([0, 1, 2].map(|i| ((p[i] as u32 * a + 255 * (255 - a) + 127) / 255) as u8))
    })
}

/// The most common color. Not a corner pixel: that is often a page border.
fn background(img: &RgbImage) -> Rgb<u8> {
    let mut counts = HashMap::new();
    for p in img.pixels() {
        *counts.entry(p.0).or_insert(0_u64) += 1;
    }
    Rgb(counts
        .into_iter()
        .max_by_key(|&(color, n)| (n, color))
        .map_or([255; 3], |(color, _)| color))
}

fn close(a: &Rgb<u8>, b: &Rgb<u8>, tolerance: u8) -> bool {
    a.0.iter()
        .zip(b.0)
        .all(|(&a, b)| a.abs_diff(b) <= tolerance)
}

fn found_near(px: &Rgb<u8>, other: &RgbImage, x: u32, y: u32, o: Options) -> bool {
    let (w, h) = other.dimensions();
    (y.saturating_sub(o.radius)..=(y + o.radius).min(h - 1)).any(|ny| {
        (x.saturating_sub(o.radius)..=(x + o.radius).min(w - 1))
            .any(|nx| close(px, other.get_pixel(nx, ny), o.tolerance))
    })
}

/// Returns `None` if the sizes differ.
pub fn compare(a: &RgbaImage, b: &RgbaImage, o: Options) -> Option<Diff> {
    if a.dimensions() != b.dimensions() || a.width() == 0 || a.height() == 0 {
        return None;
    }
    let (a, b) = (over_white(a), over_white(b));
    let (bg_a, bg_b) = (background(&a), background(&b));
    let (mut differing, mut inked) = (0, 0);
    let image = RgbImage::from_fn(a.width(), a.height(), |x, y| {
        let (pa, pb) = (a.get_pixel(x, y), b.get_pixel(x, y));
        if !close(pa, &bg_a, o.tolerance) || !close(pb, &bg_b, o.tolerance) {
            inked += 1;
        }
        // Both directions, so that ink missing from either side is reported.
        if found_near(pa, &b, x, y, o) && found_near(pb, &a, x, y, o) {
            // faded copy of the reference for orientation
            Rgb(pa.0.map(|c| 192 + c / 4))
        } else {
            differing += 1;
            Rgb([255, 0, 0])
        }
    });
    Some(Diff {
        differing,
        total: a.width() as u64 * a.height() as u64,
        inked,
        image,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use image::Rgba;

    fn page(line_x: Option<u32>, gray: u8) -> RgbaImage {
        RgbaImage::from_fn(20, 20, |x, _| {
            if Some(x) == line_x {
                Rgba([gray, gray, gray, 255])
            } else {
                Rgba([255; 4])
            }
        })
    }

    fn run(a: &RgbaImage, b: &RgbaImage) -> u64 {
        compare(a, b, Options::default()).unwrap().differing
    }

    #[test]
    fn identical() {
        assert_eq!(run(&page(Some(5), 0), &page(Some(5), 0)), 0);
    }

    #[test]
    fn one_pixel_shift_and_shade_are_tolerated() {
        assert_eq!(run(&page(Some(5), 0), &page(Some(6), 20)), 0);
    }

    #[test]
    fn missing_line_is_reported_from_either_side() {
        assert_eq!(run(&page(Some(5), 0), &page(None, 0)), 20);
        assert_eq!(run(&page(None, 0), &page(Some(5), 0)), 20);
    }

    #[test]
    fn large_shift_is_reported() {
        let d = compare(&page(Some(5), 0), &page(Some(12), 0), Options::default()).unwrap();
        assert_eq!(d.differing, 40);
        assert_eq!(d.percent(), 10.0);
        assert_eq!(d.percent_of_inked(), 100.0);
    }

    #[test]
    fn transparent_equals_white() {
        let clear = RgbaImage::new(20, 20);
        assert_eq!(run(&clear, &page(None, 0)), 0);
    }

    #[test]
    fn size_mismatch() {
        assert!(
            compare(
                &RgbaImage::new(2, 2),
                &RgbaImage::new(2, 3),
                Options::default()
            )
            .is_none()
        );
    }
}
