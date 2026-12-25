//! A [piet::RenderContext] that records a display list instead of drawing.
//!
//! Used for pens, shape builders and other overlays, which the host draws itself.
//! All geometry is recorded in the coordinate space of the recorder's initial transform
//! (the document, for overlays on the document).

// Imports
use crate::Color;
use kurbo::{Affine, BezPath, Point, Rect, Shape, Size};
use piet::{
    FixedGradient, ImageFormat, InterpolationMode, IntoBrush, LineCap, LineJoin, PaintBrush,
    RenderContext, StrokeStyle, TextLayout,
};
use piet_cairo::{CairoText, CairoTextLayout, cairo};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

/// The tolerance used when flattening shapes into bezier paths.
const PATH_TOLERANCE: f64 = 0.01;

/// Fill rule of a path.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FillRule {
    /// Non-zero winding.
    NonZero,
    /// Even-odd.
    EvenOdd,
}

/// Parameters of a stroked path.
#[derive(Debug, Clone, PartialEq)]
pub struct StrokeParams {
    /// Line width.
    pub width: f64,
    /// Dash pattern, empty for solid lines.
    pub dash: Vec<f64>,
    /// Dash offset.
    pub dash_offset: f64,
    /// Line cap.
    pub cap: LineCap,
    /// Line join.
    pub join: LineJoin,
}

/// A bitmap, used for text and images.
#[derive(Debug, Clone, PartialEq)]
pub struct Raster {
    /// Width in pixels.
    pub width: u32,
    /// Height in pixels.
    pub height: u32,
    /// Premultiplied RGBA8, without row padding.
    pub data: Vec<u8>,
    /// Maps pixel coordinates to the recorded coordinate space.
    pub transform: Affine,
}

/// Items that move together, such as the highlight of a selection.
///
/// The items are the same for as long as `id` is, only `transform` changes. So a host can turn
/// them into its own drawing objects once per id.
#[derive(Debug, Clone, PartialEq)]
pub struct ItemGroup {
    /// Unique for the content of `items`, across the process.
    pub id: u64,
    /// The items, in the coordinate space of the group. They contain no groups.
    pub items: Arc<Vec<DisplayItem>>,
    /// Maps the group space to the recorded space.
    ///
    /// It applies to the paths (and raster transforms) only. Stroke widths and dashes are
    /// lengths of the recorded space, they are not transformed.
    pub transform: Affine,
}

impl ItemGroup {
    /// A group with a new id.
    pub fn new(items: Vec<DisplayItem>) -> Self {
        static COUNTER: AtomicU64 = AtomicU64::new(1);
        Self {
            id: COUNTER.fetch_add(1, Ordering::Relaxed),
            items: Arc::new(items),
            transform: Affine::IDENTITY,
        }
    }

    /// The items with `transform` applied, for hosts that draw them one by one.
    pub fn flattened(&self) -> impl Iterator<Item = DisplayItem> {
        self.items.iter().map(|item| {
            let mut item = item.clone();
            match &mut item {
                DisplayItem::Fill { path, .. }
                | DisplayItem::Stroke { path, .. }
                | DisplayItem::ClipPush { path } => path.apply_affine(self.transform),
                DisplayItem::Raster(raster) => raster.transform = self.transform * raster.transform,
                DisplayItem::ClipPop | DisplayItem::Group(_) => {}
            }
            item
        })
    }
}

/// An item of the display list, drawn in order.
#[derive(Debug, Clone, PartialEq)]
pub enum DisplayItem {
    /// Fill a path.
    Fill {
        /// The path.
        path: BezPath,
        /// The color.
        color: Color,
        /// The fill rule.
        rule: FillRule,
    },
    /// Stroke a path.
    Stroke {
        /// The path.
        path: BezPath,
        /// The color.
        color: Color,
        /// Stroke parameters.
        stroke: StrokeParams,
    },
    /// Intersect the clip with a path (non-zero winding), until the matching [DisplayItem::ClipPop].
    ClipPush {
        /// The clip path.
        path: BezPath,
    },
    /// Remove the clip added by the last [DisplayItem::ClipPush].
    ClipPop,
    /// Draw a bitmap.
    Raster(Raster),
    /// Draw the items of a group.
    Group(ItemGroup),
}

/// An image made through the recorder.
#[derive(Debug, Clone)]
pub struct RecorderImage {
    width: usize,
    height: usize,
    data: Vec<u8>,
}

impl piet::Image for RecorderImage {
    fn size(&self) -> Size {
        Size::new(self.width as f64, self.height as f64)
    }
}

#[derive(Debug, Clone, Copy)]
struct State {
    transform: Affine,
    clips: usize,
}

/// Records drawing operations into a display list.
pub struct OverlayRecorder {
    items: Vec<DisplayItem>,
    state: State,
    stack: Vec<State>,
    raster_scale: f64,
    text: Option<CairoText>,
}

impl std::fmt::Debug for OverlayRecorder {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("OverlayRecorder")
            .field("items", &self.items)
            .finish_non_exhaustive()
    }
}

impl Default for OverlayRecorder {
    fn default() -> Self {
        Self::new(1.0)
    }
}

impl OverlayRecorder {
    /// A new recorder. `raster_scale` is the resolution for text, in pixels per coordinate unit.
    pub fn new(raster_scale: f64) -> Self {
        Self::with_buffer(Vec::new(), raster_scale)
    }

    /// Like [Self::new], reusing the allocation of `items`, which is cleared.
    pub fn with_buffer(mut items: Vec<DisplayItem>, raster_scale: f64) -> Self {
        items.clear();
        Self {
            items,
            state: State {
                transform: Affine::IDENTITY,
                clips: 0,
            },
            stack: Vec::new(),
            raster_scale,
            text: None,
        }
    }

    /// The recorded items. Closes all clips that are still open.
    pub fn into_items(mut self) -> Vec<DisplayItem> {
        while self.restore().is_ok() {}
        self.pop_clips(0);
        self.items
    }

    /// Record a group of items.
    pub fn group(&mut self, mut group: ItemGroup) {
        group.transform = self.state.transform * group.transform;
        self.items.push(DisplayItem::Group(group));
    }

    fn pop_clips(&mut self, down_to: usize) {
        for _ in down_to..self.state.clips {
            self.items.push(DisplayItem::ClipPop);
        }
        self.state.clips = down_to;
    }

    fn path(&self, shape: impl Shape) -> BezPath {
        let mut path = shape.to_path(PATH_TOLERANCE);
        path.apply_affine(self.state.transform);
        path
    }

    fn color(&mut self, brush: &impl IntoBrush<Self>, bbox: Rect) -> Color {
        match brush.make_brush(self, || bbox).into_owned() {
            PaintBrush::Color(color) => color.into(),
            // Gradients are not used by overlays.
            _ => Color::BLACK,
        }
    }

    fn record_fill(&mut self, shape: impl Shape, brush: &impl IntoBrush<Self>, rule: FillRule) {
        let color = self.color(brush, shape.bounding_box());
        let path = self.path(shape);
        self.items.push(DisplayItem::Fill { path, color, rule });
    }

    fn record_raster(&mut self, width: usize, height: usize, data: Vec<u8>, to_local: Affine) {
        self.items.push(DisplayItem::Raster(Raster {
            width: width as u32,
            height: height as u32,
            data,
            transform: self.state.transform * to_local,
        }));
    }

    fn rasterize_text(
        &self,
        layout: &CairoTextLayout,
        width: i32,
        height: i32,
    ) -> anyhow::Result<Vec<u8>> {
        let mut surface = cairo::ImageSurface::create(cairo::Format::ARgb32, width, height)?;
        {
            let cx = cairo::Context::new(&surface)?;
            cx.scale(self.raster_scale, self.raster_scale);
            let mut piet_cx = piet_cairo::CairoRenderContext::new(&cx);
            piet_cx.draw_text(layout, Point::ZERO);
            piet_cx.finish().map_err(|e| anyhow::anyhow!("{e:?}"))?;
        }
        let mut data = surface.data()?.to_vec();
        // cairo renders bgra, convert to rgba
        for px in data.as_chunks_mut::<4>().0 {
            px.swap(0, 2);
        }
        Ok(data)
    }
}

impl RenderContext for OverlayRecorder {
    type Brush = PaintBrush;
    type Text = CairoText;
    type TextLayout = CairoTextLayout;
    type Image = RecorderImage;

    fn status(&mut self) -> Result<(), piet::Error> {
        Ok(())
    }

    fn solid_brush(&mut self, color: piet::Color) -> Self::Brush {
        PaintBrush::Color(color)
    }

    fn gradient(
        &mut self,
        _gradient: impl Into<FixedGradient>,
    ) -> Result<Self::Brush, piet::Error> {
        Err(piet::Error::NotSupported)
    }

    fn clear(&mut self, region: impl Into<Option<Rect>>, color: piet::Color) {
        if let Some(region) = region.into() {
            self.record_fill(region, &color, FillRule::NonZero);
        }
    }

    fn stroke(&mut self, shape: impl Shape, brush: &impl IntoBrush<Self>, width: f64) {
        self.stroke_styled(shape, brush, width, &StrokeStyle::new());
    }

    fn stroke_styled(
        &mut self,
        shape: impl Shape,
        brush: &impl IntoBrush<Self>,
        width: f64,
        style: &StrokeStyle,
    ) {
        let color = self.color(brush, shape.bounding_box());
        let path = self.path(shape);
        // Exact for the similarity transforms used by overlays.
        let scale = self.state.transform.determinant().abs().sqrt();
        self.items.push(DisplayItem::Stroke {
            path,
            color,
            stroke: StrokeParams {
                width: width * scale,
                dash: style.dash_pattern.iter().map(|d| d * scale).collect(),
                dash_offset: style.dash_offset * scale,
                cap: style.line_cap,
                join: style.line_join,
            },
        });
    }

    fn fill(&mut self, shape: impl Shape, brush: &impl IntoBrush<Self>) {
        self.record_fill(shape, brush, FillRule::NonZero);
    }

    fn fill_even_odd(&mut self, shape: impl Shape, brush: &impl IntoBrush<Self>) {
        self.record_fill(shape, brush, FillRule::EvenOdd);
    }

    fn clip(&mut self, shape: impl Shape) {
        let path = self.path(shape);
        self.items.push(DisplayItem::ClipPush { path });
        self.state.clips += 1;
    }

    fn text(&mut self) -> &mut Self::Text {
        self.text.get_or_insert_with(CairoText::new)
    }

    fn draw_text(&mut self, layout: &Self::TextLayout, pos: impl Into<Point>) {
        let size = layout.size();
        let width = (size.width * self.raster_scale).ceil() as i32;
        let height = (size.height * self.raster_scale).ceil() as i32;
        if width <= 0 || height <= 0 {
            return;
        }
        match self.rasterize_text(layout, width, height) {
            Ok(data) => {
                let to_local = Affine::translate(pos.into().to_vec2())
                    * Affine::scale(1.0 / self.raster_scale);
                self.record_raster(width as usize, height as usize, data, to_local);
            }
            Err(e) => tracing::error!("Rasterizing overlay text failed, Err: {e:?}"),
        }
    }

    fn save(&mut self) -> Result<(), piet::Error> {
        self.stack.push(self.state);
        Ok(())
    }

    fn restore(&mut self) -> Result<(), piet::Error> {
        let prev = self.stack.pop().ok_or(piet::Error::StackUnbalance)?;
        self.pop_clips(prev.clips);
        self.state = prev;
        Ok(())
    }

    fn finish(&mut self) -> Result<(), piet::Error> {
        Ok(())
    }

    fn transform(&mut self, transform: Affine) {
        self.state.transform *= transform;
    }

    fn make_image_with_stride(
        &mut self,
        width: usize,
        height: usize,
        stride: usize,
        buf: &[u8],
        format: ImageFormat,
    ) -> Result<Self::Image, piet::Error> {
        if format != ImageFormat::RgbaPremul {
            return Err(piet::Error::NotSupported);
        }
        let data = buf
            .chunks(stride)
            .take(height)
            .flat_map(|row| &row[..width * 4])
            .copied()
            .collect();
        Ok(RecorderImage {
            width,
            height,
            data,
        })
    }

    fn draw_image(
        &mut self,
        image: &Self::Image,
        dst_rect: impl Into<Rect>,
        _interp: InterpolationMode,
    ) {
        let dst = dst_rect.into();
        let to_local = Affine::translate(dst.origin().to_vec2())
            * Affine::scale_non_uniform(
                dst.width() / image.width as f64,
                dst.height() / image.height as f64,
            );
        self.record_raster(image.width, image.height, image.data.clone(), to_local);
    }

    fn draw_image_area(
        &mut self,
        _image: &Self::Image,
        _src_rect: impl Into<Rect>,
        _dst_rect: impl Into<Rect>,
        _interp: InterpolationMode,
    ) {
        tracing::error!("draw_image_area() is not supported by the overlay recorder");
    }

    fn capture_image_area(
        &mut self,
        _src_rect: impl Into<Rect>,
    ) -> Result<Self::Image, piet::Error> {
        Err(piet::Error::NotSupported)
    }

    fn blurred_rect(&mut self, rect: Rect, _blur_radius: f64, brush: &impl IntoBrush<Self>) {
        self.record_fill(rect, brush, FillRule::NonZero);
    }

    fn current_transform(&self) -> Affine {
        self.state.transform
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn transform_and_clip_are_scoped_by_save_restore() {
        let mut cx = OverlayRecorder::new(1.0);
        cx.save().unwrap();
        cx.transform(Affine::scale(2.0));
        cx.clip(Rect::new(0.0, 0.0, 1.0, 1.0));
        cx.stroke(Rect::new(0.0, 0.0, 1.0, 1.0), &piet::Color::BLACK, 1.5);
        cx.restore().unwrap();
        cx.fill(Rect::new(0.0, 0.0, 1.0, 1.0), &piet::Color::BLACK);
        let items = cx.into_items();

        assert!(matches!(items[0], DisplayItem::ClipPush { .. }));
        assert!(matches!(&items[1], DisplayItem::Stroke { stroke, path, .. }
            if stroke.width == 3.0 && path.bounding_box().x1 == 2.0));
        assert_eq!(items[2], DisplayItem::ClipPop);
        assert!(matches!(&items[3], DisplayItem::Fill { path, .. }
            if path.bounding_box().x1 == 1.0));
    }
}
