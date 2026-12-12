// mnote — GPL-3.0-or-later. Port of rnote-engine pens/pensconfig + shortcuts + EngineConfig (the persisted part).
import CoreGraphics
import Foundation
import MnoteCore

public enum PenStyle: String, Codable, Sendable, Hashable, CaseIterable { case brush, shaper, typewriter, eraser, selector, tools }
public enum PenMode: String, Codable, Sendable, Hashable { case pen, eraser }
public enum BrushStyle: String, Codable, Sendable, Hashable, CaseIterable { case marker, solid, textured }
public enum ShaperStyle: String, Codable, Sendable, Hashable, CaseIterable { case smooth, rough }
public enum EraserStyle: String, Codable, Sendable, Hashable, CaseIterable { case trash, split }
public enum SelectorStyle: String, Codable, Sendable, Hashable, CaseIterable {
    case polygon, rectangle, single, intersectingPath = "intersecting_path"
}
public enum ToolStyle: String, Codable, Sendable, Hashable, CaseIterable {
    case verticalSpace = "verticalspace", offsetCamera = "offsetcamera", zoom, laser
}

/// The shortcut keys that exist on macOS.
public enum ShortcutKey: String, Codable, Sendable, Hashable, CaseIterable {
    case stylusPrimaryButton = "stylus_primary_button"
    case stylusSecondaryButton = "stylus_secondary_button"
    case mouseSecondaryButton = "mouse_secondary_button"
    case keyboardCtrlSpace = "keyboard_ctrl_space"
}

public enum ShortcutMode: String, Codable, Sendable, Hashable, CaseIterable { case temporary, permanent, toggle, disabled }

public enum ShortcutAction: Codable, Sendable, Hashable {
    case changePenStyle(style: PenStyle, mode: ShortcutMode)
}

public struct BrushConfig: Codable, Sendable {
    public var style: BrushStyle = .solid
    public var builderType: PenPathBuilderType = .modeled
    public var markerOptions: SmoothOptions = { var o = SmoothOptions(); o.pressureCurve = .const; o.strokeWidth = 12; return o }()
    public var solidOptions = SmoothOptions()
    public var texturedOptions = TexturedOptions()
    public var nib: Nib = .none
    /// Fixed nib orientation in radians (calligraphy).
    public var nibAngle: Double = 0.6
    /// Hold the pen still at the end of a stroke to turn it into a clean shape.
    public var shapeRecognition = false
    public init() {}

    public var layer: StrokeLayer { style == .marker ? .highlighter : .userLayer(0) }

    public var strokeStyle: Style {
        switch style {
        case .marker: .smooth(markerOptions)
        case .solid: .smooth(solidOptions)
        case .textured: .textured(texturedOptions)
        }
    }
}

public struct ShaperConfig: Codable, Sendable {
    public var builderType: ShapeBuilderType = .line
    public var style: ShaperStyle = .smooth
    public var smoothOptions = SmoothOptions()
    public var roughOptions = RoughOptions()
    public var highlightMode = false
    public var highlightOpacity = 0.45
    public var constraints = Constraints.shaperDefault
    public init() {}

    func strokeStyle() -> Style {
        func faded(_ c: RGBA?) -> RGBA? { highlightMode ? c.map { var c = $0; c.a = highlightOpacity; return c } : c }
        switch style {
        case .smooth:
            var o = smoothOptions
            o.strokeColor = faded(o.strokeColor)
            if let f = o.fillColor, f.a > 0 { o.fillColor = faded(f) }
            return .smooth(o)
        case .rough:
            var o = roughOptions
            o.strokeColor = faded(o.strokeColor)
            if let f = o.fillColor, f.a > 0 { o.fillColor = faded(f) }
            return .rough(o)
        }
    }
}

public struct TypewriterConfig: Codable, Sendable {
    public var textStyle = TextStyle()
    public var textWidth: Double = 600
    public init() {}
}

public struct EraserConfig: Codable, Sendable {
    public var style: EraserStyle = .trash
    public var width: Double = 12
    public init() {}
}

public struct SelectorConfig: Codable, Sendable {
    public var style: SelectorStyle = .rectangle
    public var resizeLockAspectRatio = false
    public init() {}
}

public struct ToolsConfig: Codable, Sendable {
    public var style: ToolStyle = .verticalSpace
    /// Vertical space: only move strokes down to the bottom border of the page the drag started on.
    public var verticalSpaceLimitToPageBottom = false
    /// Vertical space: only move strokes inside the page column the drag started in.
    public var verticalSpaceLimitToPageColumn = false
    public init() {}
}

/// Everything the app persists for the engine (JSON in UserDefaults).
public struct PenConfig: Codable, Sendable {
    public var brush = BrushConfig()
    public var shaper = ShaperConfig()
    public var typewriter = TypewriterConfig()
    public var eraser = EraserConfig()
    public var selector = SelectorConfig()
    public var tools = ToolsConfig()
    public var penModePenStyle: PenStyle = .brush
    public var penModeEraserStyle: PenStyle = .eraser
    public var shortcuts: [ShortcutKey: ShortcutAction] = PenConfig.defaultShortcuts
    /// Input from the eraser end of a stylus does not switch to eraser mode (wins over `lockEraser`).
    public var lockPen = false
    /// All input is handled in eraser mode.
    public var lockEraser = false
    public var snapPositions = false
    /// Read by importers: keep imported content inside the page borders.
    public var respectBorders = true
    public var penSounds = false
    public init() {}

    public static let defaultShortcuts: [ShortcutKey: ShortcutAction] = [
        .stylusPrimaryButton: .changePenStyle(style: .eraser, mode: .temporary),
        .stylusSecondaryButton: .changePenStyle(style: .selector, mode: .temporary),
        .mouseSecondaryButton: .changePenStyle(style: .shaper, mode: .temporary),
        .keyboardCtrlSpace: .changePenStyle(style: .tools, mode: .toggle),
    ]

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        brush = c.get(.brush, brush); shaper = c.get(.shaper, shaper); typewriter = c.get(.typewriter, typewriter)
        eraser = c.get(.eraser, eraser); selector = c.get(.selector, selector); tools = c.get(.tools, tools)
        penModePenStyle = c.get(.penModePenStyle, penModePenStyle); penModeEraserStyle = c.get(.penModeEraserStyle, penModeEraserStyle)
        shortcuts = c.get(.shortcuts, shortcuts)
        lockPen = c.get(.lockPen, lockPen); lockEraser = c.get(.lockEraser, lockEraser)
        snapPositions = c.get(.snapPositions, snapPositions); respectBorders = c.get(.respectBorders, respectBorders)
        penSounds = c.get(.penSounds, penSounds)
    }
}

// MARK: Codable for model types (MnoteCore's model has none; fields decode leniently with defaults)

extension KeyedDecodingContainer {
    /// Decodes `key`, falling back to `fallback` when missing or malformed.
    func get<T: Decodable>(_ key: Key, _ fallback: T) -> T { (try? decodeIfPresent(T.self, forKey: key)) ?? fallback }
}

extension PenPathBuilderType: Codable {}
extension Nib: Codable {}
extension ShapeBuilderType: Codable {}
extension Constraints.Ratio: Codable {}
extension PressureCurve: Codable {}
extension LineStyle: Codable {}
extension LineCap: Codable {}
extension FillStyle: Codable {}
extension TexturedDistribution: Codable {}
extension FontStyle: Codable {}
extension TextAlignment: Codable {}

extension RGBA: Codable {
    enum CodingKeys: String, CodingKey { case r, g, b, a }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(r: try c.decode(Double.self, forKey: .r), g: try c.decode(Double.self, forKey: .g), b: try c.decode(Double.self, forKey: .b), a: c.get(.a, 1))
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(r, forKey: .r); try c.encode(g, forKey: .g); try c.encode(b, forKey: .b); try c.encode(a, forKey: .a)
    }
}

extension SmoothOptions: Codable {
    enum CodingKeys: String, CodingKey { case strokeWidth, strokeColor, fillColor, pressureCurve, lineStyle, lineCap }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        strokeWidth = c.get(.strokeWidth, strokeWidth); strokeColor = c.get(.strokeColor, strokeColor); fillColor = c.get(.fillColor, fillColor)
        pressureCurve = c.get(.pressureCurve, pressureCurve); lineStyle = c.get(.lineStyle, lineStyle); lineCap = c.get(.lineCap, lineCap)
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(strokeWidth, forKey: .strokeWidth); try c.encode(strokeColor, forKey: .strokeColor); try c.encode(fillColor, forKey: .fillColor)
        try c.encode(pressureCurve, forKey: .pressureCurve); try c.encode(lineStyle, forKey: .lineStyle); try c.encode(lineCap, forKey: .lineCap)
    }
}

extension RoughOptions: Codable {
    enum CodingKeys: String, CodingKey { case strokeColor, strokeWidth, fillColor, fillStyle, hachureAngle, seed }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        strokeColor = c.get(.strokeColor, strokeColor); strokeWidth = c.get(.strokeWidth, strokeWidth); fillColor = c.get(.fillColor, fillColor)
        fillStyle = c.get(.fillStyle, fillStyle); hachureAngle = c.get(.hachureAngle, hachureAngle); seed = c.get(.seed, seed)
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(strokeColor, forKey: .strokeColor); try c.encode(strokeWidth, forKey: .strokeWidth); try c.encode(fillColor, forKey: .fillColor)
        try c.encode(fillStyle, forKey: .fillStyle); try c.encode(hachureAngle, forKey: .hachureAngle); try c.encode(seed, forKey: .seed)
    }
}

extension TexturedOptions: Codable {
    enum CodingKeys: String, CodingKey { case seed, strokeWidth, strokeColor, density, distribution, pressureCurve }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        seed = c.get(.seed, seed); strokeWidth = c.get(.strokeWidth, strokeWidth); strokeColor = c.get(.strokeColor, strokeColor)
        density = c.get(.density, density); distribution = c.get(.distribution, distribution); pressureCurve = c.get(.pressureCurve, pressureCurve)
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(seed, forKey: .seed); try c.encode(strokeWidth, forKey: .strokeWidth); try c.encode(strokeColor, forKey: .strokeColor)
        try c.encode(density, forKey: .density); try c.encode(distribution, forKey: .distribution); try c.encode(pressureCurve, forKey: .pressureCurve)
    }
}

/// Ranged attributes are not part of the persisted typewriter style.
extension TextStyle: Codable {
    enum CodingKeys: String, CodingKey { case fontFamily, fontSize, fontWeight, fontStyle, color, maxWidth, alignment }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        fontFamily = c.get(.fontFamily, fontFamily); fontSize = c.get(.fontSize, fontSize); fontWeight = c.get(.fontWeight, fontWeight)
        fontStyle = c.get(.fontStyle, fontStyle); color = c.get(.color, color); maxWidth = c.get(.maxWidth, maxWidth); alignment = c.get(.alignment, alignment)
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(fontFamily, forKey: .fontFamily); try c.encode(fontSize, forKey: .fontSize); try c.encode(fontWeight, forKey: .fontWeight)
        try c.encode(fontStyle, forKey: .fontStyle); try c.encode(color, forKey: .color); try c.encode(maxWidth, forKey: .maxWidth); try c.encode(alignment, forKey: .alignment)
    }
}

extension Constraints: Codable {
    enum CodingKeys: String, CodingKey { case enabled, ratios }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(enabled: c.get(.enabled, false), ratios: c.get(.ratios, []))
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(enabled, forKey: .enabled); try c.encode(ratios.sorted { $0.rawValue < $1.rawValue }, forKey: .ratios)
    }
}

// Sub-configs decode leniently too (missing keys keep their defaults).
extension BrushConfig {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        style = c.get(.style, style); builderType = c.get(.builderType, builderType); markerOptions = c.get(.markerOptions, markerOptions)
        solidOptions = c.get(.solidOptions, solidOptions); texturedOptions = c.get(.texturedOptions, texturedOptions)
        nib = c.get(.nib, nib); nibAngle = c.get(.nibAngle, nibAngle); shapeRecognition = c.get(.shapeRecognition, shapeRecognition)
    }
}
extension ShaperConfig {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        builderType = c.get(.builderType, builderType); style = c.get(.style, style); smoothOptions = c.get(.smoothOptions, smoothOptions)
        roughOptions = c.get(.roughOptions, roughOptions); highlightMode = c.get(.highlightMode, highlightMode)
        highlightOpacity = c.get(.highlightOpacity, highlightOpacity); constraints = c.get(.constraints, constraints)
    }
}
extension TypewriterConfig {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        textStyle = c.get(.textStyle, textStyle); textWidth = c.get(.textWidth, textWidth)
    }
}
extension EraserConfig {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        style = c.get(.style, style); width = c.get(.width, width)
    }
}
extension SelectorConfig {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        style = c.get(.style, style); resizeLockAspectRatio = c.get(.resizeLockAspectRatio, resizeLockAspectRatio)
    }
}
extension ToolsConfig {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        style = c.get(.style, style)
        verticalSpaceLimitToPageBottom = c.get(.verticalSpaceLimitToPageBottom, verticalSpaceLimitToPageBottom)
        verticalSpaceLimitToPageColumn = c.get(.verticalSpaceLimitToPageColumn, verticalSpaceLimitToPageColumn)
    }
}
