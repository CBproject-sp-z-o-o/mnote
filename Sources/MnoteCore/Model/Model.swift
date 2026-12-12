// mnote — GPL-3.0-or-later. Data model mirroring Rnote 0.15 (rnote-compose / rnote-engine).
// FROZEN SHAPE: other packages code against these types. Add fields only if needed for
// .rnote round-trip fidelity; never rename or remove. Codable lives in MnoteCore/Codec.
import CoreGraphics
import Foundation

// MARK: Primitives
// Coordinates: Double, y-down, px at 96 dpi. Affines map to Rnote's [a,b,c,d,tx,ty] exactly
// (glam DAffine2 column-major == CGAffineTransform(a,b,c,d,tx,ty)).

public struct RGBA: Sendable, Hashable {
    public var r, g, b, a: Double
    public init(r: Double, g: Double, b: Double, a: Double = 1) { self.r = r; self.g = g; self.b = b; self.a = a }
    public static let black = RGBA(r: 0, g: 0, b: 0)
    public static let white = RGBA(r: 1, g: 1, b: 1)
    public static let transparent = RGBA(r: 0, g: 0, b: 0, a: 0)
}

/// A pen-path sample. Pressure 0...1 (0.5 when the device has none).
public struct Element: Sendable, Hashable {
    public var pos: CGPoint
    public var pressure: Double
    public init(pos: CGPoint, pressure: Double = 0.5) { self.pos = pos; self.pressure = pressure }
}

public enum Segment: Sendable, Hashable {
    case lineTo(end: Element)
    case quadBezTo(cp: CGPoint, end: Element)
    case cubBezTo(cp1: CGPoint, cp2: CGPoint, end: Element)
    public var end: Element {
        switch self { case .lineTo(let e), .quadBezTo(_, let e), .cubBezTo(_, _, let e): e }
    }
}

public struct PenPath: Sendable, Hashable {
    public var start: Element
    public var segments: [Segment]
    public init(start: Element, segments: [Segment] = []) { self.start = start; self.segments = segments }
}

/// Rnote "Rectangle": axis-aligned half extents around the origin, then `affine`.
public struct TransformedRect: Sendable, Hashable {
    public var halfExtents: CGSize
    public var affine: CGAffineTransform
    public init(halfExtents: CGSize, affine: CGAffineTransform) { self.halfExtents = halfExtents; self.affine = affine }
    /// Convenience: rect from an axis-aligned CGRect.
    public init(_ r: CGRect) {
        halfExtents = CGSize(width: r.width / 2, height: r.height / 2)
        affine = CGAffineTransform(translationX: r.midX, y: r.midY)
    }
}

// MARK: Styles

public enum PressureCurve: String, Sendable, Hashable, CaseIterable { case const, linear, sqrt, cbrt, pow2, pow3 }
public enum LineStyle: String, Sendable, Hashable, CaseIterable {
    case solid, dotted, dashedNarrow = "dashed_narrow", dashedEquidistant = "dashed_equidistant", dashedWide = "dashed_wide"
}
public enum LineCap: String, Sendable, Hashable, CaseIterable { case straight, rounded }
public enum FillStyle: String, Sendable, Hashable, CaseIterable {
    case solid, hachure, zigZag = "zig_zag", zigZagLine = "zig_zag_line", crossHatch = "crosshatch", dots, dashed
}
public enum TexturedDistribution: String, Sendable, Hashable, CaseIterable {
    case uniform = "Uniform", normal = "Normal", exponential = "Exponential", reverseExponential = "ReverseExponential"
}

public struct SmoothOptions: Sendable, Hashable {
    public var strokeWidth: Double = 2
    public var strokeColor: RGBA? = .black
    public var fillColor: RGBA? = nil
    public var pressureCurve: PressureCurve = .linear
    public var lineStyle: LineStyle = .solid
    public var lineCap: LineCap = .rounded
    public init() {}
}

public struct RoughOptions: Sendable, Hashable {
    public var strokeColor: RGBA? = .black
    public var strokeWidth: Double = 2
    public var fillColor: RGBA? = nil
    public var fillStyle: FillStyle = .hachure
    public var hachureAngle: Double = -41 // stored as-is (Rnote writes degrees-like values; renderer interprets)
    public var seed: UInt64? = nil
    public init() {}
}

public struct TexturedOptions: Sendable, Hashable {
    public var seed: UInt64? = nil
    public var strokeWidth: Double = 6
    public var strokeColor: RGBA? = .black
    public var density: Double = 5
    public var distribution: TexturedDistribution = .normal
    public var pressureCurve: PressureCurve = .linear
    public init() {}
}

public enum Style: Sendable, Hashable {
    case smooth(SmoothOptions)
    case rough(RoughOptions)
    case textured(TexturedOptions)
}

// MARK: Shapes

public enum Shape: Sendable, Hashable {
    case line(start: CGPoint, end: CGPoint)
    case arrow(start: CGPoint, tip: CGPoint)
    case rect(TransformedRect)
    case ellipse(radii: CGSize, affine: CGAffineTransform)
    case quadBez(start: CGPoint, cp: CGPoint, end: CGPoint)
    case cubBez(start: CGPoint, cp1: CGPoint, cp2: CGPoint, end: CGPoint)
    case polyline(start: CGPoint, path: [CGPoint])
    case polygon(start: CGPoint, path: [CGPoint])
}

// MARK: Text

public enum FontStyle: String, Sendable, Hashable { case regular, italic }
public enum TextAlignment: String, Sendable, Hashable { case start, center, end, fill }

/// Byte offsets into the UTF-8 text (Rnote semantics).
public struct Utf8Range: Sendable, Hashable {
    public var start: Int, end: Int
    public init(start: Int, end: Int) { self.start = start; self.end = end }
}

public enum TextAttribute: Sendable, Hashable {
    case fontFamily(String)
    case fontSize(Double)
    case fontWeight(UInt16)
    case textColor(RGBA)
    case fontStyle(FontStyle)
    case underline(Bool)
    case strikethrough(Bool)
}

public struct RangedTextAttribute: Sendable, Hashable {
    public var range: Utf8Range
    public var attribute: TextAttribute
    public init(range: Utf8Range, attribute: TextAttribute) { self.range = range; self.attribute = attribute }
}

public struct TextStyle: Sendable, Hashable {
    public var fontFamily = "serif"
    public var fontSize: Double = 32
    public var fontWeight: UInt16 = 500
    public var fontStyle: FontStyle = .regular
    public var color: RGBA = .black
    public var maxWidth: Double? = nil
    public var alignment: TextAlignment = .start
    public var rangedTextAttributes: [RangedTextAttribute] = []
    public init() {}
}

// MARK: Strokes

public struct BrushStroke: Sendable, Hashable {
    public var path: PenPath
    public var style: Style
    public init(path: PenPath, style: Style) { self.path = path; self.style = style }
}

public struct ShapeStroke: Sendable, Hashable {
    public var shape: Shape
    public var style: Style
    public init(shape: Shape, style: Style) { self.shape = shape; self.style = style }
}

public struct TextStroke: Sendable, Hashable {
    public var text: String
    /// Translation = top-left corner of the text box.
    public var affine: CGAffineTransform
    public var textStyle: TextStyle
    public init(text: String, affine: CGAffineTransform, textStyle: TextStyle) { self.text = text; self.affine = affine; self.textStyle = textStyle }
}

public struct VectorImage: Sendable, Hashable {
    public var svgData: String
    public var intrinsicSize: CGSize
    public var rectangle: TransformedRect
    public init(svgData: String, intrinsicSize: CGSize, rectangle: TransformedRect) { self.svgData = svgData; self.intrinsicSize = intrinsicSize; self.rectangle = rectangle }
}

/// Raw RGBA8 premultiplied pixels (NOT png) — Rnote's on-disk representation.
public struct BitmapImage: Sendable, Hashable {
    public var pixels: Data
    public var pixelWidth: Int
    public var pixelHeight: Int
    /// Rnote's stale inner `image.rectangle`; kept only for round-trip.
    public var innerRectangle: TransformedRect
    /// Real placement.
    public var rectangle: TransformedRect
    public init(pixels: Data, pixelWidth: Int, pixelHeight: Int, innerRectangle: TransformedRect, rectangle: TransformedRect) {
        self.pixels = pixels; self.pixelWidth = pixelWidth; self.pixelHeight = pixelHeight
        self.innerRectangle = innerRectangle; self.rectangle = rectangle
    }
}

public enum Stroke: Sendable, Hashable {
    case brush(BrushStroke)
    case shape(ShapeStroke)
    case text(TextStroke)
    case vectorImage(VectorImage)
    case bitmapImage(BitmapImage)
}

// MARK: Store components

public enum StrokeLayer: Sendable, Hashable, Comparable {
    case document, image, userLayer(UInt32), highlighter
    /// Draw order: document < image < userLayer(n) < highlighter.
    public var order: (Int, UInt32) {
        switch self {
        case .document: (0, 0)
        case .image: (1, 0)
        case .userLayer(let n): (2, n)
        case .highlighter: (3, 0)
        }
    }
    public static func < (l: Self, r: Self) -> Bool { l.order < r.order }
}

public struct ChronoComponent: Sendable, Hashable {
    public var t: UInt32
    public var layer: StrokeLayer
    public init(t: UInt32, layer: StrokeLayer) { self.t = t; self.layer = layer }
}

/// Generational slot map, serialized like Rust `slotmap` 1.x: array of {"value": T|null, "version": u32}.
/// Slot 0 is a sentinel. Occupied slots have odd versions.
public struct StrokeKey: Sendable, Hashable { public var index: Int; public var version: UInt32
    public init(index: Int, version: UInt32) { self.index = index; self.version = version } }

public struct Slotmap<T: Sendable>: Sendable {
    public struct Slot: Sendable { public var value: T?; public var version: UInt32
        public init(value: T?, version: UInt32) { self.value = value; self.version = version } }
    public var slots: [Slot] = [Slot(value: nil, version: 0)]
    public init() {}
    public init(slots: [Slot]) { self.slots = slots.isEmpty ? [Slot(value: nil, version: 0)] : slots }

    public subscript(key: StrokeKey) -> T? {
        get { key.index < slots.count && slots[key.index].version == key.version ? slots[key.index].value : nil }
        set {
            guard key.index < slots.count, slots[key.index].version == key.version else { return }
            if let newValue { slots[key.index].value = newValue } else { _ = remove(key) }
        }
    }

    /// Reuses the first vacant slot (Rust slotmap uses a free list; order differences are harmless).
    public mutating func insert(_ value: T) -> StrokeKey {
        if let i = slots.indices.dropFirst().first(where: { slots[$0].value == nil }) {
            slots[i].version |= 1
            slots[i].value = value
            return StrokeKey(index: i, version: slots[i].version)
        }
        slots.append(Slot(value: value, version: 1))
        return StrokeKey(index: slots.count - 1, version: 1)
    }

    @discardableResult public mutating func remove(_ key: StrokeKey) -> T? {
        guard key.index > 0, key.index < slots.count, slots[key.index].version == key.version else { return nil }
        let v = slots[key.index].value
        slots[key.index].value = nil
        slots[key.index].version &+= 1
        return v
    }

    public var keys: [StrokeKey] {
        slots.indices.dropFirst().compactMap { slots[$0].value == nil ? nil : StrokeKey(index: $0, version: slots[$0].version) }
    }
}

// MARK: Document

public enum Orientation: String, Sendable, Hashable { case portrait, landscape }
public enum Layout: String, Sendable, Hashable, CaseIterable {
    case fixedSize = "fixed_size", continuousVertical = "continuous_vertical", semiInfinite = "semi_infinite", infinite
}
public enum PatternStyle: String, Sendable, Hashable, CaseIterable {
    case none, lines, grid, dots, isometricGrid = "isometric_grid", isometricDots = "isometric_dots"
}

public struct Format: Sendable, Hashable {
    public var width: Double = 1123
    public var height: Double = 1587
    public var dpi: Double = 96
    public var orientation: Orientation = .portrait
    public var borderColor = RGBA(r: 0.871, g: 0.867, b: 0.855)
    public var showBorders = true
    public var showOriginIndicator = true
    public init() {}
}

public struct Background: Sendable, Hashable {
    public var color: RGBA = .white
    public var pattern: PatternStyle = .dots
    public var patternSize = CGSize(width: 32, height: 32)
    public var patternColor = RGBA(r: 0.8, g: 0.9, b: 1.0)
    public init() {}
}

public struct DocumentConfig: Sendable, Hashable {
    public var format = Format()
    public var background = Background()
    public var layout: Layout = .infinite
    public init() {}
}

public struct Document: Sendable, Hashable {
    public var config = DocumentConfig()
    public var x: Double = 0
    public var y: Double = 0
    public var width: Double = 1123
    public var height: Double = 1587
    public init() {}
    public var bounds: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

public struct Camera: Sendable, Hashable {
    public var offset: CGPoint = .zero
    public var size = CGSize(width: 800, height: 600)
    public var zoom: Double = 1
    public static let zoomRange = 0.2...6.0
    public init() {}
}

/// Persisted engine state (the `engine_snapshot` of a .rnote file) — and the undo unit.
/// Value type: copies are cheap (COW arrays), safe to hand to background threads.
public struct Store: Sendable {
    public var document = Document()
    public var camera = Camera()
    public var strokes = Slotmap<Stroke>()
    /// Index-aligned with `strokes` (same slot index = same stroke).
    public var chrono = Slotmap<ChronoComponent>()
    public var chronoCounter: UInt32 = 0
    public init() {}

    public mutating func insert(_ stroke: Stroke, layer: StrokeLayer) -> StrokeKey {
        chronoCounter += 1
        let key = strokes.insert(stroke)
        // keep chrono slot vector aligned with strokes
        while chrono.slots.count < strokes.slots.count { chrono.slots.append(.init(value: nil, version: 0)) }
        chrono.slots[key.index] = .init(value: ChronoComponent(t: chronoCounter, layer: layer), version: key.version)
        return key
    }

    @discardableResult public mutating func remove(_ key: StrokeKey) -> Stroke? {
        let s = strokes.remove(key)
        if s != nil, key.index < chrono.slots.count { chrono.slots[key.index] = .init(value: nil, version: strokes.slots[key.index].version) }
        return s
    }

    /// Keys in draw order (layer, then t).
    public var drawOrder: [StrokeKey] {
        func rank(_ k: StrokeKey) -> (Int, UInt32, UInt32) {
            let c = chrono.slots[k.index].value
            let o = c?.layer.order ?? (2, 0)
            return (o.0, o.1, c?.t ?? 0)
        }
        return strokes.keys.sorted { rank($0) < rank($1) }
    }
}

// MARK: Input

public enum PointingDevice: Sendable, Hashable { case pen, eraser, mouse, cursor }

/// One input sample, produced by the AppKit canvas from NSEvent; engine/tests consume only this.
public struct InputSample: Sendable, Hashable {
    public enum Phase: Sendable, Hashable { case down, move, up, proximity, cancel }
    public var phase: Phase
    public var pos: CGPoint            // document coordinates
    public var pressure: Double?       // nil = device has none (use 0.5)
    public var tilt: CGPoint = .zero   // NSEvent.tilt, each axis -1...1
    public var rotation: Double = 0    // degrees, barrel rotation
    public var tangentialPressure: Double = 0 // -1...1
    public var time: TimeInterval
    public var device: PointingDevice
    public var buttons: Int = 0        // NSEvent.buttonMask raw value
    public var modifiers: Modifiers = []
    public init(phase: Phase, pos: CGPoint, pressure: Double?, time: TimeInterval, device: PointingDevice) {
        self.phase = phase; self.pos = pos; self.pressure = pressure; self.time = time; self.device = device
    }
}

public struct Modifiers: OptionSet, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let shift = Modifiers(rawValue: 1), control = Modifiers(rawValue: 2), option = Modifiers(rawValue: 4), command = Modifiers(rawValue: 8)
}
