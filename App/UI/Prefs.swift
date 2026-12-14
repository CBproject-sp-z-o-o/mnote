// mnote — GPL-3.0-or-later.
import SwiftUI
import MnoteCore
import MnoteEngine

extension RGBA {
    init(_ color: Color) {
        #if os(macOS)
        let c = NSColor(color).usingColorSpace(.sRGB) ?? .black
        self.init(r: c.redComponent, g: c.greenComponent, b: c.blueComponent, a: c.alphaComponent)
        #else
        var (r, g, b, a) = (CGFloat(0), CGFloat(0), CGFloat(0), CGFloat(1))
        UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a)
        self.init(r: r, g: g, b: b, a: a)
        #endif
    }
    var color: Color { Color(.sRGB, red: r, green: g, blue: b, opacity: a) }
}

/// Document defaults for new documents (JSON in UserDefaults) and the shared form model for format/layout/background.
struct DocDefaults: Codable, Equatable {
    var width = 1123.0, height = 1587.0, dpi = 96.0
    var layout = MnoteCore.Layout.infinite.rawValue
    var background = RGBA.white, pattern = PatternStyle.dots.rawValue
    var patternWidth = 32.0, patternHeight = 32.0
    var patternColor = Background().patternColor
    var borderColor = Format().borderColor
    var showBorders = true, showOriginIndicator = true

    init() {}
    init(_ c: DocumentConfig) {
        let f = c.format, b = c.background
        (width, height, dpi) = (f.width, f.height, f.dpi)
        layout = c.layout.rawValue
        (background, pattern, patternWidth, patternHeight, patternColor) = (b.color, b.pattern.rawValue, b.patternSize.width, b.patternSize.height, b.patternColor)
        (borderColor, showBorders, showOriginIndicator) = (f.borderColor, f.showBorders, f.showOriginIndicator)
    }

    var layoutValue: MnoteCore.Layout { get { MnoteCore.Layout(rawValue: layout) ?? .infinite } set { layout = newValue.rawValue } }
    var patternValue: PatternStyle { get { PatternStyle(rawValue: pattern) ?? .dots } set { pattern = newValue.rawValue } }
    var landscape: Bool { width > height }

    @MainActor func apply(to engine: Engine) {
        var f = engine.store.document.config.format
        (f.width, f.height, f.dpi, f.orientation) = (width, height, dpi, landscape ? .landscape : .portrait)
        (f.borderColor, f.showBorders, f.showOriginIndicator) = (borderColor, showBorders, showOriginIndicator)
        var b = Background()
        (b.color, b.pattern, b.patternSize, b.patternColor) = (background, patternValue, CGSize(width: patternWidth, height: patternHeight), patternColor)
        engine.setFormat(f)
        engine.setBackground(b)
        engine.setLayout(layoutValue)
    }
}

/// App-wide persisted state: pen config, palette, width presets, document defaults.
@MainActor @Observable
final class AppPrefs {
    static let shared = AppPrefs()

    var penConfig: PenConfig { didSet { save(penConfig, "penConfig") } }
    var palette: [RGBA] { didSet { save(palette, "palette") } }
    var widthPresets: [String: [Double]] { didSet { save(widthPresets, "widthPresets") } }
    var docDefaults: DocDefaults { didSet { save(docDefaults, "docDefaults") } }

    static let defaultPalette: [RGBA] = [
        RGBA(r: 0, g: 0, b: 0), RGBA(r: 0.37, g: 0.37, b: 0.39), RGBA(r: 0.88, g: 0.11, b: 0.14), RGBA(r: 1, g: 0.47, b: 0),
        RGBA(r: 0.96, g: 0.76, b: 0.07), RGBA(r: 0.2, g: 0.82, b: 0.29), RGBA(r: 0.11, g: 0.44, b: 0.89), RGBA(r: 0.57, g: 0.25, b: 0.67), RGBA(r: 1, g: 1, b: 1),
    ]
    static let defaultWidths: [String: [Double]] = ["brush": [2, 6, 14], "shaper": [2, 6, 14], "eraser": [8, 24, 64]]

    private init() {
        func load<T: Decodable>(_ key: String, _ fallback: T) -> T {
            UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) } ?? fallback
        }
        penConfig = load("penConfig", PenConfig())
        let p: [RGBA] = load("palette", Self.defaultPalette)
        palette = p.count == 9 ? p : Self.defaultPalette
        widthPresets = load("widthPresets", Self.defaultWidths)
        docDefaults = load("docDefaults", DocDefaults())
    }

    private func save<T: Encodable>(_ value: T, _ key: String) {
        if let d = try? JSONEncoder().encode(value) { UserDefaults.standard.set(d, forKey: key) }
    }

    /// New documents start with the saved pen config and document defaults.
    func configure(_ engine: Engine, isNew: Bool) {
        engine.config = penConfig
        if isNew { docDefaults.apply(to: engine) }
    }
}

// MARK: Active pen helpers (colour + width apply to what the active pen draws with)

extension Engine {
    var strokeColor: RGBA {
        get {
            switch penStyle {
            case .typewriter: config.typewriter.textStyle.color
            case .shaper: (config.shaper.style == .smooth ? config.shaper.smoothOptions.strokeColor : config.shaper.roughOptions.strokeColor) ?? .black
            default:
                switch config.brush.style {
                case .marker: config.brush.markerOptions.strokeColor ?? .black
                case .solid: config.brush.solidOptions.strokeColor ?? .black
                case .textured: config.brush.texturedOptions.strokeColor ?? .black
                }
            }
        }
        set {
            config.brush.markerOptions.strokeColor = newValue
            config.brush.solidOptions.strokeColor = newValue
            config.brush.texturedOptions.strokeColor = newValue
            config.shaper.smoothOptions.strokeColor = newValue
            config.shaper.roughOptions.strokeColor = newValue
            config.typewriter.textStyle.color = newValue
            AppPrefs.shared.penConfig = config
        }
    }

    var fillColor: RGBA {
        get { (config.shaper.style == .smooth ? config.shaper.smoothOptions.fillColor : config.shaper.roughOptions.fillColor) ?? .transparent }
        set {
            config.shaper.smoothOptions.fillColor = newValue
            config.shaper.roughOptions.fillColor = newValue
            AppPrefs.shared.penConfig = config
        }
    }

    var hasWidth: Bool { [.brush, .shaper, .eraser].contains(penStyle) }

    var penWidth: Double {
        get {
            switch penStyle {
            case .eraser: config.eraser.width
            case .shaper: config.shaper.style == .smooth ? config.shaper.smoothOptions.strokeWidth : config.shaper.roughOptions.strokeWidth
            default:
                switch config.brush.style {
                case .marker: config.brush.markerOptions.strokeWidth
                case .solid: config.brush.solidOptions.strokeWidth
                case .textured: config.brush.texturedOptions.strokeWidth
                }
            }
        }
        set {
            switch penStyle {
            case .eraser: config.eraser.width = newValue
            case .shaper: config.shaper.smoothOptions.strokeWidth = newValue; config.shaper.roughOptions.strokeWidth = newValue
            default:
                switch config.brush.style {
                case .marker: config.brush.markerOptions.strokeWidth = newValue
                case .solid: config.brush.solidOptions.strokeWidth = newValue
                case .textured: config.brush.texturedOptions.strokeWidth = newValue
                }
            }
            AppPrefs.shared.penConfig = config
        }
    }

    /// Binding into `config` that also persists the change.
    func bind<T>(_ kp: WritableKeyPath<PenConfig, T>) -> Binding<T> {
        Binding(get: { self.config[keyPath: kp] }, set: { self.config[keyPath: kp] = $0; AppPrefs.shared.penConfig = self.config })
    }

    func selectPen(_ style: PenStyle) {
        setPenStyle(style)
        AppPrefs.shared.penConfig = config
    }
}
