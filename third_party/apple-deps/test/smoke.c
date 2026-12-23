/* Lays out multi-script text in serif, sans-serif and monospace to <dir>/smoke.{png,pdf,svg}.
 * Exits non-zero if pango reports a glyph it cannot find or cairo reports an error. */
#include <cairo-pdf.h>
#include <cairo-svg.h>
#include <pango/pangocairo.h>
#include <stdio.h>

static const char *TEXT = "Latin Zażółć gęślą jaźń العربية 漢字かな 한글 😀";
static const char *FAMILIES[] = { "serif", "sans-serif", "monospace" };

static int draw(cairo_surface_t *surface, const char *name)
{
    cairo_t *cr = cairo_create(surface);
    int missing = 0;

    cairo_set_source_rgb(cr, 1, 1, 1);
    cairo_paint(cr);
    cairo_set_source_rgb(cr, 0, 0, 0);
    for (int i = 0; i < 3; i++) {
        PangoLayout *layout = pango_cairo_create_layout(cr);
        char *desc_str = g_strdup_printf("%s 26", FAMILIES[i]);
        PangoFontDescription *desc = pango_font_description_from_string(desc_str);
        char *line = g_strdup_printf("%s: %s", FAMILIES[i], TEXT);

        pango_layout_set_font_description(layout, desc);
        pango_layout_set_text(layout, line, -1);
        pango_layout_set_width(layout, 860 * PANGO_SCALE);
        cairo_move_to(cr, 20, 20 + i * 120);
        pango_cairo_show_layout(cr, layout);
        missing += pango_layout_get_unknown_glyphs_count(layout);

        pango_font_description_free(desc);
        g_free(desc_str);
        g_free(line);
        g_object_unref(layout);
    }

    cairo_status_t status = cairo_status(cr);
    cairo_destroy(cr);
    printf("%s: unknown glyphs %d, cairo %s\n", name, missing, cairo_status_to_string(status));
    return missing != 0 || status != CAIRO_STATUS_SUCCESS;
}

int main(int argc, char **argv)
{
    const char *dir = argc > 1 ? argv[1] : ".";
    char *png = g_build_filename(dir, "smoke.png", NULL);
    char *pdf = g_build_filename(dir, "smoke.pdf", NULL);
    char *svg = g_build_filename(dir, "smoke.svg", NULL);
    int failed = 0;

    printf("cairo %s, pango %s, font map type %d (1 = quartz)\n", cairo_version_string(),
           pango_version_string(),
           pango_cairo_font_map_get_font_type(PANGO_CAIRO_FONT_MAP(pango_cairo_font_map_get_default())));

    cairo_surface_t *s = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, 900, 390);
    failed |= draw(s, "png");
    failed |= cairo_surface_write_to_png(s, png) != CAIRO_STATUS_SUCCESS;
    cairo_surface_destroy(s);

    s = cairo_pdf_surface_create(pdf, 900, 390);
    failed |= draw(s, "pdf");
    cairo_surface_finish(s);
    failed |= cairo_surface_status(s) != CAIRO_STATUS_SUCCESS;
    cairo_surface_destroy(s);

    s = cairo_svg_surface_create(svg, 900, 390);
    failed |= draw(s, "svg");
    cairo_surface_finish(s);
    failed |= cairo_surface_status(s) != CAIRO_STATUS_SUCCESS;
    cairo_surface_destroy(s);

    printf("%s\n", failed ? "FAIL" : "OK");
    g_free(png);
    g_free(pdf);
    g_free(svg);
    return failed;
}
