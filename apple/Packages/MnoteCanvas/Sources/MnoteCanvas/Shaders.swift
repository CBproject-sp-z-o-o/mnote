/// Compiled at run time, so that `swift test` and Xcode build the same way.
///
/// All blending happens on sRGB encoded values, as cairo and GTK do in rnote.
let shaderSource = """
#include <metal_stdlib>
using namespace metal;

struct Camera {
    float2 scale;      // pixels per document unit
    float2 translate;  // pixels of the document anchor
    float2 viewport;   // pixels
};

static float4 ndc(float2 px, constant Camera &c) {
    float2 p = px / c.viewport * 2.0 - 1.0;
    return float4(p.x, -p.y, 0, 1);
}

constant float2 corners[6] = {
    float2(0,0), float2(1,0), float2(0,1), float2(0,1), float2(1,0), float2(1,1)
};

// MARK: images

struct Image {
    float2 origin, right, down;  // document, relative to the anchor
    float2 uvMin, uvMax;
};

struct ImageVarying {
    float4 position [[position]];
    float2 uv;
    float2 uvMin [[flat]];
    float2 uvMax [[flat]];
};

vertex ImageVarying imageVertex(uint v [[vertex_id]], uint i [[instance_id]],
                                const device Image *images [[buffer(0)]],
                                constant Camera &camera [[buffer(1)]]) {
    Image image = images[i];
    float2 corner = corners[v];
    float2 doc = image.origin + image.right * corner.x + image.down * corner.y;
    ImageVarying out;
    out.position = ndc(doc * camera.scale + camera.translate, camera);
    out.uv = mix(image.uvMin, image.uvMax, corner);
    out.uvMin = image.uvMin;
    out.uvMax = image.uvMax;
    return out;
}

fragment float4 imageFragment(ImageVarying in [[stage_in]], texture2d<float> texture [[texture(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    // Like cairo's pad extension, and keeps atlas neighbours out.
    float2 half_texel = 0.5 / float2(texture.get_width(), texture.get_height());
    return texture.sample(s, clamp(in.uv, in.uvMin + half_texel, in.uvMax - half_texel));
}

// MARK: overlay

fragment float4 maskFragment(ImageVarying in [[stage_in]], texture2d<float> mask [[texture(0)]],
                             constant float4 &color [[buffer(0)]]) {
    constexpr sampler s(filter::nearest);
    float alpha = color.a * mask.sample(s, in.uv).r;
    return float4(color.rgb * alpha, alpha);
}

struct Segment {
    float2 a, b;                        // relative to the chunk's origin
    short2 before, after;               // directions of the neighbours
    float miter_limit;
    ushort start, end;                  // 0 flat, 1 round, 2 square, 3 miter, 4 bevel
    uint item;
};

// From a chunk to pixels. Widths are not transformed, only scaled to pixels.
struct Transform {
    float2 x, y, t, viewport;
    float pixels;
};

static float2 place(float2 p, constant Transform &m) { return m.x * p.x + m.y * p.y + m.t; }

static float4 clip_space(float2 p, constant Transform &m) {
    return float4(p.x / m.viewport.x * 2 - 1, 1 - p.y / m.viewport.y * 2, 0, 1);
}

struct SegmentVarying {
    float4 position [[position]];
    float2 local;                       // pixels along the line from a, and across it
    float length [[flat]];
    float half_width [[flat]];
    float4 from [[flat]];               // the start: kind, sine and cosine of half the turn, outer side
    float4 to [[flat]];                 // the same for the end
};

// How to draw one end, where the line turns from direction `u` into `v`.
static float4 line_end(ushort kind, float2 u, float2 v, float limit) {
    if (kind < 3) return float4(kind, 0, 1, 0);
    float c = clamp(dot(u, v), -1.0, 1.0);
    float sine = sqrt((1 - c) / 2), cosine = sqrt((1 + c) / 2);
    if (kind == 3 && cosine * limit < 1) kind = 4;
    return float4(kind, sine, cosine, -sign(u.x * v.y - u.y * v.x));
}

// How far an end reaches beyond its point.
static float reach(float4 end, float h) {
    if (end.x == 0) return 0;
    return end.x == 3 ? h * end.y / end.z : h;
}

vertex SegmentVarying segmentVertex(uint v [[vertex_id]], uint i [[instance_id]],
                                    const device Segment *segments [[buffer(0)]],
                                    constant Transform &m [[buffer(1)]],
                                    const device float *widths [[buffer(2)]]) {
    Segment segment = segments[i];
    float2 a = place(segment.a, m);
    float2 b = place(segment.b, m);
    float2 d = b - a;
    float length_ = length(d);
    float2 along = length_ > 0 ? d / length_ : float2(1, 0);
    float2 across = float2(-along.y, along.x);
    float h = widths[segment.item] * m.pixels;
    float2 before = m.x * float(segment.before.x) + m.y * float(segment.before.y);
    float2 after = m.x * float(segment.after.x) + m.y * float(segment.after.y);
    before = any(before != 0) ? normalize(before) : along;
    after = any(after != 0) ? normalize(after) : along;
    SegmentVarying out;
    out.from = line_end(segment.start, before, along, segment.miter_limit);
    out.to = line_end(segment.end, along, after, segment.miter_limit);
    // No pixel further than half a pixel outside has any coverage.
    float2 pad = float2(reach(out.from, h), reach(out.to, h)) + 0.5;
    float2 corner = corners[v];
    out.local = float2(mix(-pad.x, length_ + pad.y, corner.x), mix(-h - 0.5, h + 0.5, corner.y));
    out.position = clip_space(a + along * out.local.x + across * out.local.y, m);
    out.length = length_;
    out.half_width = h;
    return out;
}

// How much of a pixel at distance d from the middle of a line lies on it.
static float across_line(float d, float h) {
    return saturate(min(d + 0.5, h) - max(d - 0.5, -h));
}

// This segment's half of a miter or bevel join, `u` beyond the point and `v` across.
static float wedge(float4 end, float u, float v, float h) {
    if (end.x < 3 || u <= -0.5) return 0;
    float outer = end.w * v;
    // Half a pixel over the middle of the join, which the other segment's half meets.
    float inside = saturate(outer * end.y - u * end.z + 1) * saturate(outer + 0.5);
    if (end.x == 4) inside *= saturate(h * end.z - (u * end.y + outer * end.z) + 0.5);
    return inside;
}

fragment float4 segmentFragment(SegmentVarying in [[stage_in]]) {
    float u = in.local.x, v = in.local.y, h = in.half_width;
    float coverage;
    if (u < 0 && in.from.x == 1) {
        coverage = across_line(length(float2(u, v)), h);
    } else if (u > in.length && in.to.x == 1) {
        coverage = across_line(length(float2(u - in.length, v)), h);
    } else {
        float from = in.from.x == 1 ? -1e9 : in.from.x == 2 ? -h : 0;
        float to = in.to.x == 1 ? 1e9 : in.length + (in.to.x == 2 ? h : 0);
        float along = saturate(min(u + 0.5, to) - max(u - 0.5, from));
        along = max(along, max(wedge(in.from, -u, v, h), wedge(in.to, u - in.length, v, h)));
        coverage = across_line(v, h) * along;
    }
    return float4(coverage);
}

struct Box {
    float2 origin, right, down;
};

struct BoxVarying {
    float4 position [[position]];
    float2 distance;                     // pixels from the middle, across each pair of edges
    float2 half_size [[flat]];
};

vertex BoxVarying boxVertex(uint v [[vertex_id]], uint i [[instance_id]],
                            const device Box *boxes [[buffer(0)]], constant Transform &m [[buffer(1)]]) {
    Box box = boxes[i];
    float2 origin = place(box.origin, m);
    float2 right = m.x * box.right.x + m.y * box.right.y;
    float2 down = m.x * box.down.x + m.y * box.down.y;
    float area = abs(right.x * down.y - right.y * down.x);
    // The distance between the edges, also of a sheared box.
    float2 size = float2(area / max(length(down), 1e-6), area / max(length(right), 1e-6));
    float2 pad = 0.5 / max(size, 1e-3);
    float2 s = mix(-pad, 1 + pad, corners[v]);
    BoxVarying out;
    out.position = clip_space(origin + right * s.x + down * s.y, m);
    out.distance = (s - 0.5) * size;
    out.half_size = size / 2;
    return out;
}

fragment float4 boxFragment(BoxVarying in [[stage_in]]) {
    return float4(across_line(in.distance.x, in.half_size.x) * across_line(in.distance.y, in.half_size.y));
}

vertex float4 fanVertex(uint v [[vertex_id]], const device float2 *points [[buffer(0)]],
                        constant Transform &m [[buffer(1)]]) {
    return clip_space(place(points[v], m), m);
}

// Also marks clips: a rectangle given in the coordinates of the transform.
vertex float4 coverVertex(uint v [[vertex_id]], constant float4 &rect [[buffer(0)]],
                          constant Transform &m [[buffer(1)]]) {
    return clip_space(place(mix(rect.xy, rect.zw, corners[v]), m), m);
}

fragment float4 coverFragment() { return float4(1.0); }

// MARK: page

struct Page {
    float4 rect;       // document, relative: min, max
    float4 background;
    float4 patternColor;
    float4 borderColor;
    float2 patternPhase;
    float2 patternSize;
    float2 borderPhase;
    float2 format;
    float pixel;       // document units per pixel
    float borderWidth; // document units, 0 for none
    uint pattern;
};

struct PageVarying {
    float4 position [[position]];
    float2 doc;
};

vertex PageVarying pageVertex(uint v [[vertex_id]], constant Page &page [[buffer(0)]],
                              constant Camera &camera [[buffer(1)]]) {
    PageVarying out;
    out.doc = mix(page.rect.xy, page.rect.zw, corners[v]);
    out.position = ndc(out.doc * camera.scale + camera.translate, camera);
    return out;
}

// How much of the pixel around x lies in the bands [k*period + from, k*period + to].
static float bandIntegral(float x, float period, float from, float to) {
    float t = x - from;
    float n = floor(t / period);
    return n * (to - from) + min(t - n * period, to - from);
}

static float bands(float x, float period, float from, float to, float pixel) {
    return saturate((bandIntegral(x + pixel * 0.5, period, from, to)
                     - bandIntegral(x - pixel * 0.5, period, from, to)) / pixel);
}

// Coverage of a line of width w, `d` is the signed distance from its center.
static float line(float d, float w, float pixel) {
    return saturate((min(d + pixel * 0.5, w * 0.5) - max(d - pixel * 0.5, -w * 0.5)) / pixel);
}

static float unite(float a, float b) { return a + b - a * b; }

// Distance to the nearest of the parallel lines n . p = k * step.
static float repeated(float value, float step) {
    return value - step * floor(value / step + 0.5);
}

static float hexagon(float2 p, float height) {
    // Pointed top hexagon in a box of width sqrt(3)/2 * height, p relative to its center.
    float halfWidth = 0.4330127 * height;
    float2 q = abs(p);
    float side = halfWidth - q.x;
    float slant = (0.5 * height - q.y - q.x * 0.5773503) * 0.8660254;
    return min(side, slant);
}

static float patternCoverage(constant Page &page, float2 p) {
    float px = page.pixel;
    float2 s = page.patternSize;
    switch (page.pattern) {
    case 1:  // lines
        return bands(p.y, s.y, 0.0, 0.5, px);
    case 2:  // grid
        return unite(bands(p.y, s.y, 0.0, 0.5, px), bands(p.x, s.x, 0.0, 0.5, px));
    case 3: {  // dots, 1.5 wide with corner radius 0.5
        if (px > 0.75) {
            return bands(p.x, s.x, 0.0, 1.5, px) * bands(p.y, s.y, 0.0, 1.5, px) * 0.905;
        }
        float2 q = p - 0.75;
        q -= s * floor(q / s + 0.5);
        float2 d = abs(q) - float2(0.25);
        float distance = length(max(d, 0.0)) + min(max(d.x, d.y), 0.0) - 0.5;
        return saturate(0.5 - distance / px);
    }
    case 4: {  // isometric grid, spacing is the side of the triangles
        float spacing = s.y;
        float width = spacing * 1.7320508;
        float2 q = p - float2(0.25, 0.0);
        float2 n = float2(spacing, -width) / length(float2(spacing, width));
        float2 m = float2(spacing, width) / length(float2(spacing, width));
        float step = width * spacing / length(float2(spacing, width));
        float a = line(repeated(dot(n, q), step), 0.5, px);
        float b = line(repeated(dot(m, q), step), 0.5, px);
        float c = line(repeated(q.x, width * 0.5), 0.5, px);
        return unite(unite(a, b), c);
    }
    case 5: {  // isometric dots: hexagons of height 2
        float spacing = s.y;
        float2 period = float2(spacing * 1.7320508, spacing);
        float2 center = float2(0.8660254, 1.0);
        float2 a = p - center;
        a -= period * floor(a / period + 0.5);
        float2 b = p - center - period * 0.5;
        b -= period * floor(b / period + 0.5);
        float inside = max(hexagon(a, 2.0), hexagon(b, 2.0));
        return saturate(0.5 + inside / px);
    }
    default:
        return 0.0;
    }
}

fragment float4 pageFragment(PageVarying in [[stage_in]], constant Page &page [[buffer(0)]]) {
    float3 color = mix(float3(1.0), page.background.rgb, page.background.a);
    float pattern = page.pattern == 0 ? 0.0 : patternCoverage(page, in.doc + page.patternPhase);
    color = mix(color, page.patternColor.rgb, pattern * page.patternColor.a);
    if (page.borderWidth > 0.0) {
        float2 p = in.doc + page.borderPhase;
        float w = page.borderWidth;
        float border = unite(bands(p.x, page.format.x, -w, w, page.pixel),
                             bands(p.y, page.format.y, -w, w, page.pixel));
        color = mix(color, page.borderColor.rgb, border * page.borderColor.a);
    }
    return float4(color, 1.0);
}

// MARK: simple shapes, all in pixels

struct Shape {
    float4 rect;    // pixels: min, max
    float4 color;   // straight alpha
    float4 params;  // kind, radius or half width, sigma
};

struct ShapeVarying {
    float4 position [[position]];
    float2 px;
};

vertex ShapeVarying shapeVertex(uint v [[vertex_id]], constant Shape &shape [[buffer(0)]],
                                constant Camera &camera [[buffer(1)]]) {
    float pad = shape.params.x == 1 ? shape.params.z * 3.0 : 1.0 + shape.params.y;
    ShapeVarying out;
    out.px = mix(shape.rect.xy - pad, shape.rect.zw + pad, corners[v]);
    out.position = ndc(out.px, camera);
    return out;
}

static float erf_(float x) {
    float a = abs(x);
    float t = 1.0 + (0.278393 + (0.230389 + 0.078108 * a * a) * a) * a;
    t *= t;
    return sign(x) - sign(x) / (t * t);
}

static float segment(float2 p, float2 a, float2 b) {
    float2 pa = p - a, ba = b - a;
    return length(pa - ba * saturate(dot(pa, ba) / dot(ba, ba)));
}

fragment float4 shapeFragment(ShapeVarying in [[stage_in]], constant Shape &shape [[buffer(0)]]) {
    float2 p = in.px, lo = shape.rect.xy, hi = shape.rect.zw;
    float coverage = 0.0;
    switch (int(shape.params.x)) {
    case 0: {  // rounded rectangle
        float r = shape.params.y;
        float2 half_size = (hi - lo) * 0.5;
        float2 d = abs(p - (lo + hi) * 0.5) - half_size + r;
        float distance = length(max(d, 0.0)) + min(max(d.x, d.y), 0.0) - r;
        coverage = saturate(0.5 - distance);
        break;
    }
    case 1: {  // gaussian shadow of a rectangle
        float s = shape.params.z * 1.4142136;
        float2 c = 0.5 * float2(erf_((p.x - lo.x) / s) - erf_((p.x - hi.x) / s),
                                erf_((p.y - lo.y) / s) - erf_((p.y - hi.y) / s));
        coverage = c.x * c.y;
        break;
    }
    case 2: {  // cross with round caps, params.y is the half width
        float d = min(segment(p, lo, hi), segment(p, float2(lo.x, hi.y), float2(hi.x, lo.y)));
        coverage = saturate(0.5 - (d - shape.params.y));
        break;
    }
    }
    float alpha = shape.color.a * coverage;
    return float4(shape.color.rgb * alpha, alpha);
}
"""
