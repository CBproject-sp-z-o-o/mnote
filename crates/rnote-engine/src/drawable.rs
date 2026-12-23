// Imports
use crate::engine::EngineView;
use p2d::bounding_volume::Aabb;
use piet::RenderContext;

/// Trait for types that can draw themselves on a [piet::RenderContext].
pub trait Drawable {
    /// Draw itself.
    ///
    /// The implementers are expected to save/restore the drawing context.
    ///
    /// `image_scale` is the scale-factor of generated images within the type.
    /// The content should not be zoomed by it!
    fn draw(&self, cx: &mut impl piet::RenderContext, image_scale: f64) -> anyhow::Result<()>;

    /// Draw itself to a [cairo::Context].
    fn draw_to_cairo(&self, cx: &cairo::Context, image_scale: f64) -> anyhow::Result<()> {
        let mut piet_cx = piet_cairo::CairoRenderContext::new(cx);
        self.draw(&mut piet_cx, image_scale)?;
        piet_cx.finish().map_err(|e| anyhow::anyhow!("{e:?}"))
    }
}

/// Trait for types that can draw themselves on the document.
///
/// In the coordinate space of the document.
pub trait DrawableOnDoc {
    /// Bounds on the document.
    fn bounds_on_doc(&self, engine_view: &EngineView) -> Option<Aabb>;

    /// Draw itself on the document.
    ///
    /// The implementers are expected to save/restore the drawing context.
    fn draw_on_doc(
        &self,
        cx: &mut piet_cairo::CairoRenderContext,
        engine_view: &EngineView,
    ) -> anyhow::Result<()>;

    /// Draw itself to a [cairo::Context]
    fn draw_on_doc_to_cairo(
        &self,
        cx: &cairo::Context,
        engine_view: &EngineView,
    ) -> anyhow::Result<()> {
        let mut piet_cx = piet_cairo::CairoRenderContext::new(cx);
        self.draw_on_doc(&mut piet_cx, engine_view)?;
        piet_cx.finish().map_err(|e| anyhow::anyhow!("{e:?}"))
    }
}
