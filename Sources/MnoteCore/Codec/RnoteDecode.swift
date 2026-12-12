// mnote — GPL-3.0-or-later.
import CoreGraphics
import Foundation

// Decodes the JSONSerialization tree (kept as NSDictionary/NSArray: no bridging copies) leniently: missing keys
// take Rust `Default` values, and layouts of every Rnote version since 0.5.0 are recognised structurally
// (see `store`, `affine`, `penPath`).
typealias Obj = NSDictionary

enum RnoteDecode {
    static func store(from data: Data) throws -> Store {
        guard let root = try JSONSerialization.jsonObject(with: data) as? Obj,
              let versionString = root["version"] as? String, let version = semver(versionString),
              let payload = root["data"] as? Obj
        else { throw RnoteFileError.malformed("missing version/data") }
        guard !version.lexicographicallyPrecedes([0, 5, 0]) else { throw RnoteFileError.unsupportedVersion(versionString) }

        // >=0.5.10: engine_snapshot; 0.5.0...0.5.9: top-level {document|sheet, store_snapshot}.
        let snap: Obj
        if let s = payload["engine_snapshot"] as? Obj { snap = s }
        else if let ss = payload["store_snapshot"] as? Obj {
            let m = NSMutableDictionary(dictionary: ss)
            m["document"] = payload["document"] ?? payload["sheet"]
            snap = m
        } else { throw RnoteFileError.malformed("no engine_snapshot") }

        var s = Store()
        s.document = document(snap["document"] as? Obj)
        s.camera = camera(snap["camera"] as? Obj) // absent before 0.9
        s.strokes = Slotmap(slots: try (snap["stroke_components"] as? NSArray ?? []).map { (e: Any) -> Slotmap<Stroke>.Slot in
            let o = e as? Obj
            return .init(value: try (o?["value"] as? Obj).map(stroke), version: version32(o))
        })
        s.chrono.slots = (snap["chrono_components"] as? NSArray ?? []).map { (e: Any) -> Slotmap<ChronoComponent>.Slot in
            let o = e as? Obj
            return .init(value: (o?["value"] as? Obj).map(chrono), version: version32(o))
        }
        while s.chrono.slots.count < s.strokes.slots.count { s.chrono.slots.append(.init(value: nil, version: 0)) }
        s.chronoCounter = UInt32(truncatingIfNeeded: (snap["chrono_counter"] as? NSNumber)?.int64Value ?? 0)
        return s
    }

    private static func semver(_ v: String) -> [Int]? {
        let p = v.split(whereSeparator: { "-+".contains($0) }).first.map { $0.split(separator: ".").compactMap { Int($0) } }
        return p?.count == 3 ? p : nil
    }

    private static func version32(_ o: Obj?) -> UInt32 { UInt32(truncatingIfNeeded: (o?["version"] as? NSNumber)?.int64Value ?? 0) }

    // MARK: Scalars
    private static func num(_ a: Any?) -> Double? { (a as? NSNumber)?.doubleValue }
    private static func int(_ a: Any?) -> Int? { (a as? NSNumber)?.intValue }

    /// Externally tagged enum: the dictionary's single (key, value).
    private static func tagged(_ a: Any?) -> (String, Obj)? {
        guard let d = a as? Obj, let k = d.allKeys.first as? String, let v = d[k] as? Obj else { return nil }
        return (k, v)
    }

    private static func vec(_ a: Any?) -> CGPoint? {
        guard let v = a as? NSArray, v.count == 2, let x = num(v[0]), let y = num(v[1]) else { return nil }
        return CGPoint(x: x, y: y)
    }

    private static func color(_ a: Any?) -> RGBA {
        let o = a as? Obj
        return RGBA(r: num(o?["r"]) ?? 0, g: num(o?["g"]) ?? 0, b: num(o?["b"]) ?? 0, a: num(o?["a"]) ?? 1)
    }

    /// `Option<Color>`: absent → default, null → nil.
    private static func optColor(_ o: Obj, _ k: String, _ d: RGBA?) -> RGBA? {
        guard let v = o[k] else { return d }
        return v is NSNull ? nil : color(v)
    }

    private static func en<E: RawRepresentable>(_ a: Any?, _ d: E, alias: [String: E] = [:]) -> E where E.RawValue == String {
        guard let s = a as? String else { return d }
        return E(rawValue: s) ?? alias[s] ?? d
    }

    /// 6-array (0.15), `transform` alias, or nalgebra `{"affine": [9]}` column-major (<0.15).
    private static func affine(_ o: Obj) -> CGAffineTransform {
        var a = o["affine"] ?? o["transform"]
        if let t = a as? Obj { a = t["affine"] }
        let v = (a as? NSArray)?.compactMap(num) ?? []
        switch v.count {
        case 6: return CGAffineTransform(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5])
        case 9: return CGAffineTransform(a: v[0], b: v[1], c: v[3], d: v[4], tx: v[6], ty: v[7])
        default: return .identity
        }
    }

    private static func rect(_ a: Any?) -> TransformedRect {
        guard let o = a as? Obj else { return TransformedRect(halfExtents: .zero, affine: .identity) }
        let he = vec((o["cuboid"] as? Obj)?["half_extents"]) ?? .zero
        return TransformedRect(halfExtents: CGSize(width: he.x, height: he.y), affine: affine(o))
    }

    // MARK: Pen path
    private static func element(_ a: Any?) -> Element {
        let o = a as? Obj
        return Element(pos: vec(o?["pos"]) ?? .zero, pressure: num(o?["pressure"]) ?? 0.5)
    }

    /// 0.5.0...0.5.8 stored `path` as a flat array of dot/line/quadbez/cubbez segments, each with its own start.
    private static func penPath(_ a: Any?) -> PenPath {
        if let o = a as? Obj {
            return PenPath(start: element(o["start"]), segments: (o["segments"] as? NSArray ?? []).compactMap(segment))
        }
        let segs = a as? NSArray ?? []
        guard let first = tagged(segs.firstObject)?.1 else { return PenPath(start: Element(pos: .zero)) }
        return PenPath(start: element(first["start"] ?? first["element"]), segments: segs.compactMap(segment))
    }

    private static func segment(_ a: Any) -> Segment? {
        guard let (k, o) = tagged(a) else { return nil }
        let end = element(o["end"] ?? o["element"])
        switch k {
        case "lineto", "line", "dot": return .lineTo(end: end)
        case "quadbezto", "quadbez": return .quadBezTo(cp: vec(o["cp"]) ?? .zero, end: end)
        case "cubbezto", "cubbez": return .cubBezTo(cp1: vec(o["cp1"]) ?? .zero, cp2: vec(o["cp2"]) ?? .zero, end: end)
        default: return nil
        }
    }

    // MARK: Style
    private static func style(_ a: Any?) -> Style {
        guard let (k, o) = tagged(a) else { return .smooth(smooth(Obj())) }
        switch k {
        case "rough": return .rough(rough(o))
        case "textured": return .textured(textured(o))
        default: return .smooth(smooth(o))
        }
    }

    private static func smooth(_ o: Obj) -> SmoothOptions {
        var s = SmoothOptions()
        s.strokeWidth = num(o["stroke_width"]) ?? 2
        s.strokeColor = optColor(o, "stroke_color", .black)
        s.fillColor = optColor(o, "fill_color", nil)
        s.pressureCurve = en(o["pressure_curve"], .linear)
        s.lineStyle = en(o["line_style"], .solid)
        s.lineCap = en(o["line_cap"], .straight) // Rust default; Model's init differs
        return s
    }

    private static func rough(_ o: Obj) -> RoughOptions {
        var r = RoughOptions()
        r.strokeColor = optColor(o, "stroke_color", .black)
        r.strokeWidth = num(o["stroke_width"]) ?? 2.4
        r.fillColor = optColor(o, "fill_color", nil)
        r.fillStyle = en(o["fill_style"], .hachure, alias: ["Hachure": .solid]) // pre-0.5.9 spelling
        r.hachureAngle = num(o["hachure_angle"]) ?? -0.715585
        r.seed = (o["seed"] as? NSNumber)?.uint64Value
        return r
    }

    private static func textured(_ o: Obj) -> TexturedOptions {
        var t = TexturedOptions()
        t.seed = (o["seed"] as? NSNumber)?.uint64Value
        t.strokeWidth = num(o["stroke_width"]) ?? 6
        t.strokeColor = optColor(o, "stroke_color", .black)
        t.density = num(o["density"]) ?? 5
        t.distribution = en(o["distribution"], .normal)
        t.pressureCurve = en(o["pressure_curve"], .linear)
        return t
    }

    // MARK: Shape
    private static func shape(_ a: Any?) throws -> Shape {
        guard let (k, o) = tagged(a) else { throw RnoteFileError.malformed("bad shape") }
        let p = { (key: String) in vec(o[key]) ?? .zero }
        let path = { (o["path"] as? NSArray ?? []).compactMap(vec) }
        switch k {
        case "line": return .line(start: p("start"), end: p("end"))
        case "arrow": return .arrow(start: p("start"), tip: p("tip"))
        case "rect": return .rect(rect(o))
        case "ellipse":
            let r = p("radii")
            return .ellipse(radii: CGSize(width: r.x, height: r.y), affine: affine(o))
        case "quadbez": return .quadBez(start: p("start"), cp: p("cp"), end: p("end"))
        case "cubbez": return .cubBez(start: p("start"), cp1: p("cp1"), cp2: p("cp2"), end: p("end"))
        case "polyline": return .polyline(start: p("start"), path: path())
        case "polygon": return .polygon(start: p("start"), path: path())
        default: throw RnoteFileError.malformed("unknown shape \(k)")
        }
    }

    // MARK: Text
    private static func textAttribute(_ a: Any?) -> TextAttribute? {
        guard let d = a as? Obj, let k = d.allKeys.first as? String, let v = d[k] else { return nil }
        switch k {
        case "font_family": return (v as? String).map(TextAttribute.fontFamily)
        case "font_size": return num(v).map(TextAttribute.fontSize)
        case "font_weight": return (v as? NSNumber).map { .fontWeight($0.uint16Value) }
        case "text_color": return .textColor(color(v))
        case "font_style": return .fontStyle(en(v, .regular))
        case "underline": return (v as? NSNumber).map { .underline($0.boolValue) }
        case "strikethrough": return (v as? NSNumber).map { .strikethrough($0.boolValue) }
        default: return nil
        }
    }

    private static func textStyle(_ o: Obj?) -> TextStyle {
        var t = TextStyle()
        guard let o else { return t }
        t.fontFamily = o["font_family"] as? String ?? t.fontFamily
        t.fontSize = num(o["font_size"]) ?? t.fontSize
        t.fontWeight = (o["font_weight"] as? NSNumber)?.uint16Value ?? t.fontWeight
        t.fontStyle = en(o["font_style"], t.fontStyle)
        t.color = o["color"].map(color) ?? t.color
        t.maxWidth = num(o["max_width"])
        t.alignment = en(o["alignment"], t.alignment)
        t.rangedTextAttributes = (o["ranged_text_attributes"] as? NSArray ?? []).compactMap {
            guard let e = $0 as? Obj, let r = e["range"] as? Obj, let a = textAttribute(e["attribute"]) else { return nil }
            return RangedTextAttribute(range: Utf8Range(start: int(r["start"]) ?? 0, end: int(r["end"]) ?? 0), attribute: a)
        }
        return t
    }

    // MARK: Strokes
    private static func stroke(_ v: Obj) throws -> Stroke {
        guard let (k, o) = tagged(v) else { throw RnoteFileError.malformed("bad stroke") }
        switch k {
        case "brushstroke": return .brush(BrushStroke(path: penPath(o["path"]), style: style(o["style"])))
        case "shapestroke": return .shape(ShapeStroke(shape: try shape(o["shape"]), style: style(o["style"])))
        case "textstroke":
            return .text(TextStroke(text: o["text"] as? String ?? "", affine: affine(o), textStyle: textStyle(o["text_style"] as? Obj)))
        case "vectorimage":
            let sz = vec(o["intrinsic_size"]) ?? .zero
            return .vectorImage(VectorImage(svgData: o["svg_data"] as? String ?? "", intrinsicSize: CGSize(width: sz.x, height: sz.y), rectangle: rect(o["rectangle"])))
        case "bitmapimage":
            let img = o["image"] as? Obj
            return .bitmapImage(BitmapImage(
                pixels: Data(base64Encoded: img?["data"] as? String ?? "") ?? Data(),
                pixelWidth: int(img?["pixel_width"]) ?? 0, pixelHeight: int(img?["pixel_height"]) ?? 0,
                innerRectangle: rect(img?["rectangle"]), rectangle: rect(o["rectangle"])))
        default: throw RnoteFileError.malformed("unknown stroke \(k)")
        }
    }

    private static func chrono(_ o: Obj) -> ChronoComponent {
        var layer = StrokeLayer.userLayer(0)
        switch o["layer"] {
        case let s as String: // unit variants (capitalised before 0.6)
            switch s.lowercased() { case "highlighter": layer = .highlighter; case "image": layer = .image; case "document": layer = .document; default: break }
        case let d as Obj: layer = .userLayer(UInt32(truncatingIfNeeded: (d.allValues.first as? NSNumber)?.int64Value ?? 0))
        default: break
        }
        return ChronoComponent(t: UInt32(truncatingIfNeeded: (o["t"] as? NSNumber)?.int64Value ?? 0), layer: layer)
    }

    // MARK: Document
    private static func document(_ d: Obj?) -> Document {
        var doc = Document()
        guard let d else { return doc }
        // <0.13 kept format/background/layout directly on the document; snap_positions is dropped.
        let c = d["config"] as? Obj ?? d
        if let f = c["format"] as? Obj {
            doc.config.format.width = num(f["width"]) ?? doc.config.format.width
            doc.config.format.height = num(f["height"]) ?? doc.config.format.height
            doc.config.format.dpi = num(f["dpi"]) ?? doc.config.format.dpi
            doc.config.format.orientation = en(f["orientation"], .portrait)
            doc.config.format.borderColor = f["border_color"].map(color) ?? doc.config.format.borderColor
            doc.config.format.showBorders = (f["show_borders"] as? NSNumber)?.boolValue ?? true
            doc.config.format.showOriginIndicator = (f["show_origin_indicator"] as? NSNumber)?.boolValue ?? true
        }
        if let b = c["background"] as? Obj {
            doc.config.background.color = b["color"].map(color) ?? .white
            doc.config.background.pattern = en(b["pattern"], .dots)
            doc.config.background.patternSize = vec(b["pattern_size"]).map { CGSize(width: $0.x, height: $0.y) } ?? doc.config.background.patternSize
            doc.config.background.patternColor = b["pattern_color"].map(color) ?? doc.config.background.patternColor
        }
        doc.config.layout = en(c["layout"] ?? c["expand_mode"], .infinite, alias: ["endless_vertical": .continuousVertical])
        doc.x = num(d["x"]) ?? 0
        doc.y = num(d["y"]) ?? 0
        doc.width = num(d["width"]) ?? doc.config.format.width
        doc.height = num(d["height"]) ?? doc.config.format.height
        return doc
    }

    private static func camera(_ o: Obj?) -> Camera {
        var c = Camera()
        c.offset = vec(o?["offset"]) ?? CGPoint(x: -96, y: -96) // Rnote's Camera::default
        c.size = vec(o?["size"]).map { CGSize(width: $0.x, height: $0.y) } ?? c.size
        c.zoom = num(o?["zoom"]) ?? 1
        return c
    }
}
