//! Composite the output of `Engine::present()` into a PNG, the way a GPU host does it.
//!
//! `cargo run --example present_png -- <input.rnote> <output.png>`

use futures::executor::block_on;
use parry2d_f64::bounding_volume::Aabb;
use parry2d_f64::math::Vector2;
use rnote_compose::Color;
use rnote_compose::overlay::{DisplayItem, FillRule};
use rnote_engine::Engine;
use rnote_engine::document::background::PatternStyle;
use rnote_engine::engine::{Blend, EngineSnapshot, ImageDraw, PagePresentation, Presentation};

fn main() -> anyhow::Result<()> {
    let mut args = std::env::args().skip(1);
    let (Some(input), Some(output)) = (args.next(), args.next()) else {
        anyhow::bail!("usage: present_png <input.rnote> <output.png>");
    };

    let snapshot = block_on(EngineSnapshot::load_from_rnote_bytes(std::fs::read(input)?))?;
    let mut engine = Engine::default();
    let mut rx = engine.take_engine_tasks_rx().unwrap();
    let _ = engine.load_snapshot(snapshot);
    let bounds = engine
        .bounds_w_content_extended()
        .unwrap_or_else(|| engine.document.bounds());
    let _ = engine.camera.zoom_to(1.0);
    let _ = engine.camera_set_size(bounds.extents());
    let _ = engine.camera_set_offset(bounds.mins);
    // Drop the renderings that load_snapshot() started for the camera of the file.
    let _ = engine.clear_rendering();
    let _ = engine.update_content_rendering_current_viewport();

    let mut presentation = Presentation::default();
    loop {
        engine.present(bounds, &mut presentation);
        if presentation.placeholders.is_empty() {
            break;
        }
        let task = block_on(rx.recv()).unwrap();
        let _ = engine.handle_engine_task(task);
    }

    let surface = cairo::ImageSurface::create(
        cairo::Format::ARgb32,
        bounds.extents().x.ceil() as i32,
        bounds.extents().y.ceil() as i32,
    )?;
    {
        let cx = cairo::Context::new(&surface)?;
        cx.translate(-bounds.mins.x, -bounds.mins.y);
        let page = &presentation.page;
        rectangle(&cx, page.doc_bounds);
        cx.clip();
        draw_page(&cx, page, bounds)?;

        // Draws of one stroke are composited together before the stroke is blended.
        for stroke in presentation.images.chunk_by(|a, b| a.group == b.group) {
            cx.push_group();
            for image in stroke {
                draw_image(&cx, image)?;
            }
            cx.pop_group_to_source()?;
            cx.set_operator(match stroke[0].blend {
                Blend::Over => cairo::Operator::Over,
                Blend::Multiply => cairo::Operator::Multiply,
            });
            cx.paint()?;
            cx.set_operator(cairo::Operator::Over);
        }
        draw_overlay(&cx, &presentation.overlay)?;
    }
    surface.write_to_png(&mut std::fs::File::create(output)?)?;
    println!(
        "{} image draws, document bounds {:?}",
        presentation.images.len(),
        bounds
    );
    Ok(())
}

fn set_color(cx: &cairo::Context, color: Color) {
    cx.set_source_rgba(color.r, color.g, color.b, color.a);
}

fn rectangle(cx: &cairo::Context, b: Aabb) {
    cx.rectangle(b.mins.x, b.mins.y, b.extents().x, b.extents().y);
}

/// A simplified background: the host draws the pattern with its own shaders.
fn draw_page(cx: &cairo::Context, page: &PagePresentation, view: Aabb) -> anyhow::Result<()> {
    set_color(cx, page.background_color);
    cx.paint()?;

    let step = page.pattern_size;
    let lines = |from: f64, to: f64, step: f64| {
        ((from / step).floor() as i64..=(to / step).ceil() as i64).map(move |i| i as f64 * step)
    };
    set_color(cx, page.pattern_color);
    match page.pattern {
        PatternStyle::None => {}
        PatternStyle::Dots => {
            for y in lines(view.mins.y, view.maxs.y, step.y) {
                for x in lines(view.mins.x, view.maxs.x, step.x) {
                    cx.rectangle(x, y, 1.5, 1.5);
                }
            }
            cx.fill()?;
        }
        style => {
            cx.set_line_width(0.5);
            for y in lines(view.mins.y, view.maxs.y, step.y) {
                cx.move_to(view.mins.x, y + 0.25);
                cx.line_to(view.maxs.x, y + 0.25);
            }
            if style == PatternStyle::Grid {
                for x in lines(view.mins.x, view.maxs.x, step.x) {
                    cx.move_to(x + 0.25, view.mins.y);
                    cx.line_to(x + 0.25, view.maxs.y);
                }
            }
            cx.stroke()?;
        }
    }

    if page.show_borders {
        set_color(cx, page.border_color);
        cx.set_line_width(1.0);
        let mut y = page.doc_bounds.mins.y;
        while y < page.doc_bounds.maxs.y {
            cx.rectangle(
                page.doc_bounds.mins.x,
                y,
                page.format_size.x,
                page.format_size.y,
            );
            y += page.format_size.y;
        }
        cx.stroke()?;
    }
    Ok(())
}

fn draw_rgba(
    cx: &cairo::Context,
    data: &[u8],
    width: u32,
    height: u32,
    matrix: cairo::Matrix,
) -> anyhow::Result<()> {
    let mut bgra = data.to_vec();
    for px in bgra.as_chunks_mut::<4>().0 {
        px.swap(0, 2);
    }
    let source = cairo::ImageSurface::create_for_data(
        bgra,
        cairo::Format::ARgb32,
        width as i32,
        height as i32,
        width as i32 * 4,
    )?;
    cx.save()?;
    cx.transform(matrix);
    cx.set_source_surface(&source, 0.0, 0.0)?;
    cx.source().set_extend(cairo::Extend::Pad);
    cx.rectangle(0.0, 0.0, width as f64, height as f64);
    cx.fill()?;
    cx.restore()?;
    Ok(())
}

fn draw_image(cx: &cairo::Context, image: &ImageDraw) -> anyhow::Result<()> {
    let [origin, right, _, bottom] = image.quad;
    let x = (right - origin) / image.width as f64;
    let y = (bottom - origin) / image.height as f64;
    let matrix = cairo::Matrix::new(x.x, x.y, y.x, y.y, origin.x, origin.y);
    draw_rgba(cx, &image.data, image.width, image.height, matrix)
}

fn draw_overlay(cx: &cairo::Context, items: &[DisplayItem]) -> anyhow::Result<()> {
    let path = |path: &kurbo::BezPath| {
        cx.new_path();
        let mut last = Vector2::ZERO;
        for el in path.elements() {
            match *el {
                kurbo::PathEl::MoveTo(p) => {
                    cx.move_to(p.x, p.y);
                    last = Vector2::new(p.x, p.y);
                }
                kurbo::PathEl::LineTo(p) => {
                    cx.line_to(p.x, p.y);
                    last = Vector2::new(p.x, p.y);
                }
                kurbo::PathEl::QuadTo(c, p) => {
                    let c = Vector2::new(c.x, c.y);
                    let end = Vector2::new(p.x, p.y);
                    let c1 = last + (c - last) * (2.0 / 3.0);
                    let c2 = end + (c - end) * (2.0 / 3.0);
                    cx.curve_to(c1.x, c1.y, c2.x, c2.y, end.x, end.y);
                    last = end;
                }
                kurbo::PathEl::CurveTo(a, b, p) => {
                    cx.curve_to(a.x, a.y, b.x, b.y, p.x, p.y);
                    last = Vector2::new(p.x, p.y);
                }
                kurbo::PathEl::ClosePath => cx.close_path(),
            }
        }
    };

    for item in items.iter().flat_map(|item| match item {
        DisplayItem::Group(group) => group.flattened().collect(),
        item => vec![item.clone()],
    }) {
        match &item {
            DisplayItem::Fill {
                path: p,
                color,
                rule,
            } => {
                path(p);
                set_color(cx, *color);
                cx.set_fill_rule(match rule {
                    FillRule::NonZero => cairo::FillRule::Winding,
                    FillRule::EvenOdd => cairo::FillRule::EvenOdd,
                });
                cx.fill()?;
            }
            DisplayItem::Stroke {
                path: p,
                color,
                stroke,
            } => {
                path(p);
                set_color(cx, *color);
                cx.set_line_width(stroke.width);
                cx.set_dash(&stroke.dash, stroke.dash_offset);
                cx.set_line_cap(match stroke.cap {
                    piet::LineCap::Butt => cairo::LineCap::Butt,
                    piet::LineCap::Round => cairo::LineCap::Round,
                    piet::LineCap::Square => cairo::LineCap::Square,
                });
                cx.set_line_join(match stroke.join {
                    piet::LineJoin::Miter { .. } => cairo::LineJoin::Miter,
                    piet::LineJoin::Round => cairo::LineJoin::Round,
                    piet::LineJoin::Bevel => cairo::LineJoin::Bevel,
                });
                cx.stroke()?;
            }
            DisplayItem::ClipPush { path: p } => {
                cx.save()?;
                path(p);
                cx.set_fill_rule(cairo::FillRule::Winding);
                cx.clip();
            }
            DisplayItem::ClipPop => cx.restore()?,
            DisplayItem::Group(_) => {}
            DisplayItem::Raster(r) => {
                let [a, b, c, d, e, f] = r.transform.as_coeffs();
                let matrix = cairo::Matrix::new(a, b, c, d, e, f);
                draw_rgba(cx, &r.data, r.width, r.height, matrix)?;
            }
        }
    }
    Ok(())
}
