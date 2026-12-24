//! Immutable frames and their C layout.
//!
//! A frame owns everything its [MnoteFrameView] points to, so it stays valid until released,
//! whatever happens to the document.

// Imports
use kurbo::PathEl;
use piet::{LineCap, LineJoin};
use rnote_compose::Color;
use rnote_compose::overlay::{DisplayItem, FillRule, ItemGroup};
use rnote_engine::engine::{Blend, Presentation};
use std::sync::Arc;

/// `MnoteImage.blend`.
#[repr(u32)]
#[derive(Debug, Clone, Copy)]
pub enum MnoteBlend {
    Over = 0,
    Multiply = 1,
}

/// `MnoteOverlayItem.kind`.
#[repr(u32)]
#[derive(Debug, Clone, Copy)]
pub enum MnoteOverlayKind {
    Fill = 0,
    Stroke = 1,
    /// Intersect the clip with the path until the matching `ClipPop`.
    ClipPush = 2,
    ClipPop = 3,
    Raster = 4,
    /// Draw the group at `MnoteOverlayItem.group`. Only after overlay groups were turned on.
    Group = 5,
}

/// `MnotePathElement.verb`, with 1, 1, 2, 3 and 0 points.
#[repr(u32)]
#[derive(Debug, Clone, Copy)]
pub enum MnotePathVerb {
    Move = 0,
    Line = 1,
    Quad = 2,
    Cubic = 3,
    Close = 4,
}

/// The view onto the document: surface = document * zoom - offset. Sizes are in points.
#[repr(C)]
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct MnoteCamera {
    /// In surface points (document coordinates times zoom).
    pub offset_x: f64,
    pub offset_y: f64,
    pub zoom: f64,
    /// Pixels per point of the screen.
    pub scale_factor: f64,
    pub width: f64,
    pub height: f64,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, Default)]
pub struct MnoteRect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

/// sRGB, straight alpha.
#[repr(C)]
#[derive(Debug, Clone, Copy, Default)]
pub struct MnoteColor {
    pub r: f32,
    pub g: f32,
    pub b: f32,
    pub a: f32,
}

impl From<Color> for MnoteColor {
    fn from(c: Color) -> Self {
        Self {
            r: c.r as f32,
            g: c.g as f32,
            b: c.b as f32,
            a: c.a as f32,
        }
    }
}

/// A stroke image. All coordinates are document coordinates.
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct MnoteImage {
    /// Equal ids mean equal pixels, across frames and documents.
    pub id: u64,
    /// Consecutive images of a group are one stroke: composite them `Over` among themselves,
    /// then blend the result with `blend`.
    pub group: u64,
    /// Premultiplied RGBA8, `width * height * 4` bytes.
    pub data: *const u8,
    pub len: usize,
    pub width: u32,
    pub height: u32,
    /// x, y of the top-left, top-right, bottom-right and bottom-left corners.
    pub quad: [f64; 8],
    /// `MnoteBlend`.
    pub blend: u32,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, Default)]
pub struct MnotePathElement {
    /// `MnotePathVerb`.
    pub verb: u32,
    pub points: [f64; 6],
}

#[repr(C)]
#[derive(Debug, Clone, Copy, Default)]
pub struct MnoteOverlayItem {
    /// `MnoteOverlayKind`.
    pub kind: u32,
    /// Fill: 1 for even-odd, else non-zero.
    pub even_odd: u32,
    /// Fill and stroke.
    pub color: MnoteColor,
    /// Stroke, in document coordinates.
    pub stroke_width: f64,
    pub dash_offset: f64,
    pub miter_limit: f64,
    /// 0 butt, 1 round, 2 square.
    pub cap: u32,
    /// 0 miter, 1 round, 2 bevel.
    pub join: u32,
    /// Range in `MnoteFrameView.path`.
    pub path_start: usize,
    pub path_len: usize,
    /// Range in `MnoteFrameView.dashes`.
    pub dash_start: usize,
    pub dash_len: usize,
    /// Raster: index in `MnoteFrameView.rasters`.
    pub raster: usize,
    /// Group: index in `MnoteFrameView.groups`.
    pub group: usize,
}

/// A bitmap in the overlay (text, mostly).
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct MnoteRaster {
    /// Premultiplied RGBA8, `width * height * 4` bytes.
    pub data: *const u8,
    pub len: usize,
    pub width: u32,
    pub height: u32,
    /// Affine a, b, c, d, tx, ty mapping pixels to document coordinates.
    pub transform: [f64; 6],
}

/// The items of a group, in its own coordinates. They never change for one id, and are the same
/// memory in every frame which shows the group. They contain no groups.
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct MnoteGroupContent {
    pub items: *const MnoteOverlayItem,
    pub item_count: usize,
    pub path: *const MnotePathElement,
    pub path_count: usize,
    pub dashes: *const f64,
    pub dash_count: usize,
    pub rasters: *const MnoteRaster,
    pub raster_count: usize,
}

/// Items which move together, such as the highlight of a selection.
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct MnoteGroup {
    /// Unique for the content, never reused. Build what you draw once per id.
    pub id: u64,
    /// Affine a, b, c, d, tx, ty from group to document coordinates. Applies to the paths and
    /// raster transforms, not to stroke widths and dashes, which are document lengths.
    pub transform: [f64; 6],
    /// Valid as long as the frame.
    pub content: *const MnoteGroupContent,
}

/// The page below the strokes. Lengths are in document coordinates.
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct MnotePage {
    /// Strokes are clipped to these bounds.
    pub doc_bounds: MnoteRect,
    pub background: MnoteColor,
    /// 0 none, 1 lines, 2 grid, 3 dots, 4 isometric grid, 5 isometric dots.
    pub pattern: u32,
    pub pattern_width: f64,
    pub pattern_height: f64,
    pub pattern_color: MnoteColor,
    pub format_width: f64,
    pub format_height: f64,
    pub show_borders: bool,
    pub border_color: MnoteColor,
    pub show_origin_indicator: bool,
}

/// Draw order: page, images, overlay items. Pointers are null when their count is 0.
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct MnoteFrameView {
    /// Pass to `mnote_frame_acquire` to get only newer frames.
    pub seq: u64,
    /// The last command reflected, see `mnote_pen_push`.
    pub applied_command: u64,
    /// The engine's camera.
    pub camera: MnoteCamera,
    /// Grows when the engine moved or zoomed the view by itself. Adopt `camera` then.
    pub camera_revision: u64,
    /// The last `mnote_camera_set` applied.
    pub host_camera_seq: u64,
    /// The range of camera offsets the document allows at the current zoom.
    pub offset_min_x: f64,
    pub offset_min_y: f64,
    pub offset_max_x: f64,
    pub offset_max_y: f64,
    pub page: MnotePage,
    pub images: *const MnoteImage,
    pub image_count: usize,
    /// Bounds of strokes still being rendered.
    pub placeholders: *const MnoteRect,
    pub placeholder_count: usize,
    pub items: *const MnoteOverlayItem,
    pub item_count: usize,
    pub path: *const MnotePathElement,
    pub path_count: usize,
    pub dashes: *const f64,
    pub dash_count: usize,
    pub rasters: *const MnoteRaster,
    pub raster_count: usize,
    /// The engine wants `mnote_tick` for the next display frame.
    pub animating: bool,
    pub groups: *const MnoteGroup,
    pub group_count: usize,
}

/// The camera related part of a frame.
#[derive(Debug, Clone, Copy, Default)]
pub(crate) struct FrameCamera {
    pub camera: MnoteCamera,
    pub revision: u64,
    pub host_seq: u64,
    pub offset_min: [f64; 2],
    pub offset_max: [f64; 2],
}

/// A published frame.
#[derive(Debug)]
pub(crate) struct FrameData {
    pub view: MnoteFrameView,
    // Owners of what `view` points to. Never mutated after construction.
    _image_data: Vec<glib::Bytes>,
    _images: Vec<MnoteImage>,
    _placeholders: Vec<MnoteRect>,
    _overlay: Overlay,
    _groups: Vec<MnoteGroup>,
    _group_data: Vec<Arc<GroupData>>,
}

// SAFETY: immutable after construction, the raw pointers only point into owned heap data.
unsafe impl Send for FrameData {}
unsafe impl Sync for FrameData {}

/// A display list in the C layout.
#[derive(Debug, Default)]
pub(crate) struct Overlay {
    items: Vec<MnoteOverlayItem>,
    path: Vec<MnotePathElement>,
    dashes: Vec<f64>,
    raster_data: Vec<Vec<u8>>,
    rasters: Vec<MnoteRaster>,
}

impl Overlay {
    fn push(&mut self, item: DisplayItem) {
        let mut out = MnoteOverlayItem::default();
        let path = &mut self.path;
        let mut set_path = |out: &mut MnoteOverlayItem, p: kurbo::BezPath| {
            out.path_start = path.len();
            path.extend(p.iter().map(path_element));
            out.path_len = path.len() - out.path_start;
        };
        match item {
            DisplayItem::Fill {
                path: p,
                color,
                rule,
            } => {
                out.kind = MnoteOverlayKind::Fill as u32;
                out.even_odd = (rule == FillRule::EvenOdd) as u32;
                out.color = color.into();
                set_path(&mut out, p);
            }
            DisplayItem::Stroke {
                path: p,
                color,
                stroke,
            } => {
                out.kind = MnoteOverlayKind::Stroke as u32;
                out.color = color.into();
                out.stroke_width = stroke.width;
                out.dash_offset = stroke.dash_offset;
                out.cap = match stroke.cap {
                    LineCap::Butt => 0,
                    LineCap::Round => 1,
                    LineCap::Square => 2,
                };
                (out.join, out.miter_limit) = match stroke.join {
                    LineJoin::Miter { limit } => (0, limit),
                    LineJoin::Round => (1, 0.0),
                    LineJoin::Bevel => (2, 0.0),
                };
                out.dash_start = self.dashes.len();
                out.dash_len = stroke.dash.len();
                self.dashes.extend(stroke.dash);
                set_path(&mut out, p);
            }
            DisplayItem::ClipPush { path: p } => {
                out.kind = MnoteOverlayKind::ClipPush as u32;
                set_path(&mut out, p);
            }
            DisplayItem::ClipPop => out.kind = MnoteOverlayKind::ClipPop as u32,
            // Handled by the caller.
            DisplayItem::Group(_) => return,
            DisplayItem::Raster(r) => {
                out.kind = MnoteOverlayKind::Raster as u32;
                out.raster = self.rasters.len();
                self.rasters.push(MnoteRaster {
                    data: r.data.as_ptr(),
                    len: r.data.len(),
                    width: r.width,
                    height: r.height,
                    transform: r.transform.as_coeffs(),
                });
                // Moving the Vec keeps its heap buffer where `data` points.
                self.raster_data.push(r.data);
            }
        }
        self.items.push(out);
    }
}

/// The converted content of a group, shared by the frames which show it.
#[derive(Debug)]
pub(crate) struct GroupData {
    id: u64,
    content: MnoteGroupContent,
    // What `content` points to.
    _overlay: Overlay,
}

// SAFETY: immutable after construction, the raw pointers only point into owned heap data.
unsafe impl Send for GroupData {}
unsafe impl Sync for GroupData {}

impl GroupData {
    fn new(group: &ItemGroup) -> Self {
        let mut overlay = Overlay::default();
        for item in group.items.iter() {
            overlay.push(item.clone());
        }
        let content = MnoteGroupContent {
            items: ptr(&overlay.items),
            item_count: overlay.items.len(),
            path: ptr(&overlay.path),
            path_count: overlay.path.len(),
            dashes: ptr(&overlay.dashes),
            dash_count: overlay.dashes.len(),
            rasters: ptr(&overlay.rasters),
            raster_count: overlay.rasters.len(),
        };
        Self {
            id: group.id,
            content,
            _overlay: overlay,
        }
    }
}

/// An acquired frame. Release with `mnote_frame_release`.
pub struct MnoteFrame(pub(crate) Arc<FrameData>);

fn ptr<T>(v: &[T]) -> *const T {
    if v.is_empty() {
        std::ptr::null()
    } else {
        v.as_ptr()
    }
}

fn path_element(el: PathEl) -> MnotePathElement {
    let (verb, pts): (MnotePathVerb, &[kurbo::Point]) = match &el {
        PathEl::MoveTo(a) => (MnotePathVerb::Move, std::slice::from_ref(a)),
        PathEl::LineTo(a) => (MnotePathVerb::Line, std::slice::from_ref(a)),
        PathEl::QuadTo(a, b) => (MnotePathVerb::Quad, &[*a, *b]),
        PathEl::CurveTo(a, b, c) => (MnotePathVerb::Cubic, &[*a, *b, *c]),
        PathEl::ClosePath => (MnotePathVerb::Close, &[]),
    };
    let mut points = [0.0; 6];
    for (dst, p) in points.as_chunks_mut::<2>().0.iter_mut().zip(pts) {
        *dst = [p.x, p.y];
    }
    MnotePathElement {
        verb: verb as u32,
        points,
    }
}

impl FrameData {
    /// Takes the overlay out of `presentation`, the images are shared with it.
    pub(crate) fn new(
        seq: u64,
        applied_command: u64,
        camera: FrameCamera,
        animating: bool,
        presentation: &mut Presentation,
        groups: Option<&mut Vec<Arc<GroupData>>>,
    ) -> Self {
        let p = &presentation.page;
        let mins = p.doc_bounds.mins;
        let extents = p.doc_bounds.maxs - p.doc_bounds.mins;
        let page = MnotePage {
            doc_bounds: MnoteRect {
                x: mins[0],
                y: mins[1],
                width: extents[0],
                height: extents[1],
            },
            background: p.background_color.into(),
            pattern: p.pattern as u32,
            pattern_width: p.pattern_size[0],
            pattern_height: p.pattern_size[1],
            pattern_color: p.pattern_color.into(),
            format_width: p.format_size[0],
            format_height: p.format_size[1],
            show_borders: p.show_borders,
            border_color: p.border_color.into(),
            show_origin_indicator: p.show_origin_indicator,
        };

        let image_data: Vec<glib::Bytes> =
            presentation.images.iter().map(|i| i.data.clone()).collect();
        let images: Vec<MnoteImage> = presentation
            .images
            .iter()
            .zip(&image_data)
            .map(|(i, data)| {
                let mut quad = [0.0; 8];
                for (dst, v) in quad.as_chunks_mut::<2>().0.iter_mut().zip(i.quad) {
                    *dst = [v[0], v[1]];
                }
                MnoteImage {
                    id: i.id.0,
                    group: i.group,
                    data: data[..].as_ptr(),
                    len: data.len(),
                    width: i.width,
                    height: i.height,
                    quad,
                    blend: match i.blend {
                        Blend::Over => MnoteBlend::Over,
                        Blend::Multiply => MnoteBlend::Multiply,
                    } as u32,
                }
            })
            .collect();

        let placeholders: Vec<MnoteRect> = presentation
            .placeholders
            .iter()
            .map(|b| MnoteRect {
                x: b.mins[0],
                y: b.mins[1],
                width: b.maxs[0] - b.mins[0],
                height: b.maxs[1] - b.mins[1],
            })
            .collect();

        let mut overlay = Overlay::default();
        let mut shown = Vec::new();
        let mut group_data: Vec<Arc<GroupData>> = Vec::new();
        let keep_groups = groups.is_some();
        let keep_cache = groups;
        for item in presentation.overlay.drain(..) {
            let DisplayItem::Group(group) = item else {
                overlay.push(item);
                continue;
            };
            if !keep_groups {
                group.flattened().for_each(|item| overlay.push(item));
                continue;
            }
            // Converted once per id, however long it is shown.
            let data = keep_cache
                .iter()
                .flat_map(|cache| cache.iter())
                .find(|data| data.id == group.id)
                .cloned()
                .unwrap_or_else(|| Arc::new(GroupData::new(&group)));
            overlay.items.push(MnoteOverlayItem {
                kind: MnoteOverlayKind::Group as u32,
                group: shown.len(),
                ..Default::default()
            });
            shown.push(MnoteGroup {
                id: group.id,
                transform: group.transform.as_coeffs(),
                content: &data.content,
            });
            group_data.push(data);
        }

        if let Some(cache) = keep_cache {
            cache.clone_from(&group_data);
        }

        let view = MnoteFrameView {
            seq,
            applied_command,
            camera: camera.camera,
            camera_revision: camera.revision,
            host_camera_seq: camera.host_seq,
            offset_min_x: camera.offset_min[0],
            offset_min_y: camera.offset_min[1],
            offset_max_x: camera.offset_max[0],
            offset_max_y: camera.offset_max[1],
            page,
            images: ptr(&images),
            image_count: images.len(),
            placeholders: ptr(&placeholders),
            placeholder_count: placeholders.len(),
            items: ptr(&overlay.items),
            item_count: overlay.items.len(),
            path: ptr(&overlay.path),
            path_count: overlay.path.len(),
            dashes: ptr(&overlay.dashes),
            dash_count: overlay.dashes.len(),
            rasters: ptr(&overlay.rasters),
            raster_count: overlay.rasters.len(),
            animating,
            groups: ptr(&shown),
            group_count: shown.len(),
        };

        Self {
            view,
            _image_data: image_data,
            _images: images,
            _placeholders: placeholders,
            _overlay: overlay,
            _groups: shown,
            _group_data: group_data,
        }
    }
}
