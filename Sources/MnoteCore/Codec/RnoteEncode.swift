// mnote — GPL-3.0-or-later.
import CoreGraphics
import Foundation

// Builds the JSON tree exactly as Rnote 0.15 serializes it. `r` rounds to 3 dp where Rnote uses its `_dp3`
// serializers; arrow/polyline/polygon points, text font_size/max_width and the camera are written unrounded.
typealias Dict = [String: Any]

enum RnoteEncode {
    static func json(_ s: Store) -> Obj {
        let snapshot: Obj = [
            "document": document(s.document),
            "camera": ["offset": xy(s.camera.offset), "size": [s.camera.size.width, s.camera.size.height], "zoom": s.camera.zoom] as Obj,
            "stroke_components": s.strokes.slots.map { slot($0.value.map(stroke), $0.version) },
            "chrono_components": s.chrono.slots.map { slot($0.value.map(chrono), $0.version) },
            "chrono_counter": Int(s.chronoCounter),
        ]
        return ["version": RnoteFile.currentVersion, "data": ["engine_snapshot": snapshot] as Obj]
    }

    private static func slot(_ v: Obj?, _ version: UInt32) -> Obj { ["value": v ?? NSNull(), "version": Int(version)] }

    private static func r(_ x: Double) -> Double { (x * 1000).rounded() / 1000 }
    private static func xy(_ p: CGPoint) -> [Double] { [p.x, p.y] }
    private static func xyr(_ p: CGPoint) -> [Double] { [r(p.x), r(p.y)] }
    private static func opt<T>(_ v: T?) -> Any { v.map { $0 as Any } ?? NSNull() }

    private static func color(_ c: RGBA) -> Obj { ["r": r(c.r), "g": r(c.g), "b": r(c.b), "a": r(c.a)] }
    private static func optColor(_ c: RGBA?) -> Any { c.map(color) ?? NSNull() }

    private static func affine(_ t: CGAffineTransform) -> [Double] { [t.a, t.b, t.c, t.d, t.tx, t.ty].map(r) }

    private static func rect(_ t: TransformedRect) -> Obj {
        ["cuboid": ["half_extents": [r(t.halfExtents.width), r(t.halfExtents.height)]] as Obj, "affine": affine(t.affine)]
    }

    private static func element(_ e: Element) -> Obj { ["pos": xyr(e.pos), "pressure": r(e.pressure)] }

    private static func segment(_ s: Segment) -> Obj {
        switch s {
        case .lineTo(let e): ["lineto": ["end": element(e)] as Obj]
        case .quadBezTo(let cp, let e): ["quadbezto": ["cp": xyr(cp), "end": element(e)] as Obj]
        case .cubBezTo(let c1, let c2, let e): ["cubbezto": ["cp1": xyr(c1), "cp2": xyr(c2), "end": element(e)] as Obj]
        }
    }

    private static func style(_ s: Style) -> Obj {
        switch s {
        case .smooth(let o):
            ["smooth": ["stroke_width": r(o.strokeWidth), "stroke_color": optColor(o.strokeColor), "fill_color": optColor(o.fillColor),
                        "pressure_curve": o.pressureCurve.rawValue, "line_style": o.lineStyle.rawValue, "line_cap": o.lineCap.rawValue] as Obj]
        case .rough(let o):
            ["rough": ["stroke_color": optColor(o.strokeColor), "stroke_width": r(o.strokeWidth), "fill_color": optColor(o.fillColor),
                       "fill_style": o.fillStyle.rawValue, "hachure_angle": r(o.hachureAngle), "seed": opt(o.seed)] as Obj]
        case .textured(let o):
            ["textured": ["seed": opt(o.seed), "stroke_width": r(o.strokeWidth), "stroke_color": optColor(o.strokeColor), "density": r(o.density),
                          "distribution": o.distribution.rawValue, "pressure_curve": o.pressureCurve.rawValue] as Obj]
        }
    }

    private static func shape(_ s: Shape) -> Obj {
        switch s {
        case .line(let a, let b): ["line": ["start": xyr(a), "end": xyr(b)] as Obj]
        case .arrow(let a, let t): ["arrow": ["start": xy(a), "tip": xy(t)] as Obj]
        case .rect(let t): ["rect": rect(t)]
        case .ellipse(let radii, let t): ["ellipse": ["radii": [r(radii.width), r(radii.height)], "affine": affine(t)] as Obj]
        case .quadBez(let a, let cp, let b): ["quadbez": ["start": xyr(a), "cp": xyr(cp), "end": xyr(b)] as Obj]
        case .cubBez(let a, let c1, let c2, let b): ["cubbez": ["start": xyr(a), "cp1": xyr(c1), "cp2": xyr(c2), "end": xyr(b)] as Obj]
        case .polyline(let a, let p): ["polyline": ["start": xy(a), "path": p.map(xy)] as Obj]
        case .polygon(let a, let p): ["polygon": ["start": xy(a), "path": p.map(xy)] as Obj]
        }
    }

    private static func textAttribute(_ a: TextAttribute) -> Obj {
        switch a {
        case .fontFamily(let v): ["font_family": v]
        case .fontSize(let v): ["font_size": v]
        case .fontWeight(let v): ["font_weight": Int(v)]
        case .textColor(let v): ["text_color": color(v)]
        case .fontStyle(let v): ["font_style": v.rawValue]
        case .underline(let v): ["underline": v]
        case .strikethrough(let v): ["strikethrough": v]
        }
    }

    private static func stroke(_ s: Stroke) -> Obj {
        switch s {
        case .brush(let b):
            return ["brushstroke": ["path": ["start": element(b.path.start), "segments": b.path.segments.map(segment)] as Obj, "style": style(b.style)] as Obj]
        case .shape(let b):
            return ["shapestroke": ["shape": shape(b.shape), "style": style(b.style)] as Obj]
        case .text(let t):
            let st = t.textStyle
            let textStyle: Obj = [
                "font_family": st.fontFamily, "font_size": st.fontSize, "font_weight": Int(st.fontWeight), "font_style": st.fontStyle.rawValue,
                "color": color(st.color), "max_width": opt(st.maxWidth), "alignment": st.alignment.rawValue,
                "ranged_text_attributes": st.rangedTextAttributes.map {
                    ["range": ["start": $0.range.start, "end": $0.range.end] as Obj, "attribute": textAttribute($0.attribute)] as Obj
                },
            ]
            return ["textstroke": ["text": t.text, "affine": affine(t.affine), "text_style": textStyle] as Obj]
        case .vectorImage(let v):
            return ["vectorimage": ["svg_data": v.svgData, "intrinsic_size": [r(v.intrinsicSize.width), r(v.intrinsicSize.height)], "rectangle": rect(v.rectangle)] as Obj]
        case .bitmapImage(let b):
            let image: Obj = ["data": b.pixels.base64EncodedString(), "rectangle": rect(b.innerRectangle), "pixel_width": b.pixelWidth,
                              "pixel_height": b.pixelHeight, "memory_format": "R8g8b8a8Premultiplied"]
            return ["bitmapimage": ["image": image, "rectangle": rect(b.rectangle)] as Obj]
        }
    }

    private static func chrono(_ c: ChronoComponent) -> Obj {
        let layer: Any = switch c.layer {
        case .userLayer(let n): ["user_layer": Int(n)] as Obj
        case .highlighter: "highlighter"
        case .image: "image"
        case .document: "document"
        }
        return ["t": Int(c.t), "layer": layer]
    }

    private static func document(_ d: Document) -> Obj {
        let f = d.config.format, b = d.config.background
        let config: Obj = [
            "format": ["width": r(f.width), "height": r(f.height), "dpi": r(f.dpi), "orientation": f.orientation.rawValue, "border_color": color(f.borderColor),
                       "show_borders": f.showBorders, "show_origin_indicator": f.showOriginIndicator] as Obj,
            "background": ["color": color(b.color), "pattern": b.pattern.rawValue, "pattern_size": [r(b.patternSize.width), r(b.patternSize.height)],
                           "pattern_color": color(b.patternColor)] as Obj,
            "layout": d.config.layout.rawValue,
        ]
        return ["config": config, "x": r(d.x), "y": r(d.y), "width": r(d.width), "height": r(d.height)]
    }
}
