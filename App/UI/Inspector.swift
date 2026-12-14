// mnote — GPL-3.0-or-later.
import SwiftUI
import MnoteCore
import MnoteEngine

extension RawRepresentable where RawValue == String {
    var label: String { rawValue.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "crosshatch", with: "cross hatch").capitalized }
}

extension ShapeBuilderType {
    var symbol: String {
        switch self {
        case .line: "line.diagonal"
        case .arrow: "arrow.up.right"
        case .rectangle: "rectangle"
        case .grid: "grid"
        case .coordSystem2D: "chart.xyaxis.line"
        case .coordSystem3D: "cube"
        case .quadrantCoordSystem2D: "plus.square"
        case .ellipse: "circle"
        case .fociEllipse: "oval"
        case .quadbez: "scribble.variable"
        case .cubbez: "point.topleft.down.to.point.bottomright.curvepath"
        case .polyline: "chart.xyaxis.line"
        case .polygon: "pentagon"
        }
    }
    var title: String {
        switch self {
        case .coordSystem2D: "Coordinate System 2D"
        case .line, .arrow, .rectangle, .grid, .ellipse, .polyline, .polygon: label
        case .quadbez: "Quadratic Bézier"
        case .cubbez: "Cubic Bézier"
        case .coordSystem3D: "Coordinate System 3D"
        case .quadrantCoordSystem2D: "Quadrant Coordinate System"
        case .fociEllipse: "Ellipse with Foci"

        }
    }
}

extension ToolStyle {
    var title: String {
        switch self {
        case .verticalSpace: "Vertical Space"
        case .offsetCamera: "Offset Camera"
        case .zoom: "Zoom"
        case .laser: "Laser Pointer"
        }
    }
    var symbol: String {
        switch self {
        case .verticalSpace: "arrow.up.and.down.text.horizontal"
        case .offsetCamera: "hand.draw"
        case .zoom: "magnifyingglass"
        case .laser: "scope"
        }
    }
}

extension SelectorStyle {
    var title: String {
        switch self {
        case .polygon: "Polygon"
        case .rectangle: "Rectangle"
        case .single: "Single"
        case .intersectingPath: "Intersecting Path"
        }
    }
}

extension BrushConfig {
    var activePressure: PressureCurve {
        get { switch style { case .marker: markerOptions.pressureCurve; case .solid: solidOptions.pressureCurve; case .textured: texturedOptions.pressureCurve } }
        set { switch style { case .marker: markerOptions.pressureCurve = newValue; case .solid: solidOptions.pressureCurve = newValue; case .textured: texturedOptions.pressureCurve = newValue } }
    }
}

/// Per-pen options of the active pen plus colour palette and width presets.
struct PenInspector: View {
    let engine: Engine
    private var prefs: AppPrefs { .shared }

    var body: some View {
        Form {
            Section(engine.penStyle.title) {
                switch engine.penStyle {
                case .brush: brush
                case .shaper: shaper
                case .typewriter: typewriter
                case .eraser: eraser
                case .selector: selector
                case .tools: tools
                }
            }
            if engine.penStyle == .brush || engine.penStyle == .shaper || engine.penStyle == .typewriter { colours }
            if engine.hasWidth { widths }
        }
        .formStyle(.grouped)
    }

    // MARK: Pens

    @ViewBuilder private var brush: some View {
        Picker("Style", selection: engine.bind(\.brush.style)) { ForEach(BrushStyle.allCases, id: \.self) { Text($0.label).tag($0) } }
        Picker("Builder", selection: engine.bind(\.brush.builderType)) { ForEach(PenPathBuilderType.allCases, id: \.self) { Text($0.label).tag($0) } }
        Picker("Pressure Curve", selection: engine.bind(\.brush.activePressure)) { ForEach(PressureCurve.allCases, id: \.self) { Text($0.label).tag($0) } }
        if engine.config.brush.style == .textured {
            Slider(value: engine.bind(\.brush.texturedOptions.density), in: 1...20) { Text("Density") }
            Picker("Distribution", selection: engine.bind(\.brush.texturedOptions.distribution)) {
                ForEach(TexturedDistribution.allCases, id: \.self) { Text($0.rawValue.replacingOccurrences(of: "Exponential", with: " Exponential").trimmingCharacters(in: .whitespaces)).tag($0) }
            }
        }
        Picker("Nib", selection: engine.bind(\.brush.nib)) { ForEach(Nib.allCases, id: \.self) { Text($0.label).tag($0) } }
        if engine.config.brush.nib == .calligraphy {
            Slider(value: engine.bind(\.brush.nibAngle), in: 0...Double.pi) { Text("Nib Angle") }
        }
        Toggle("Shape Recognition", isOn: engine.bind(\.brush.shapeRecognition))
    }

    @ViewBuilder private var shaper: some View {
        Picker("Shape", selection: engine.bind(\.shaper.builderType)) {
            ForEach(ShapeBuilderType.allCases, id: \.self) { Label($0.title, systemImage: $0.symbol).tag($0) }
        }
        Picker("Style", selection: engine.bind(\.shaper.style)) { ForEach(ShaperStyle.allCases, id: \.self) { Text($0.label).tag($0) } }
        if engine.config.shaper.style == .smooth {
            Picker("Line Style", selection: engine.bind(\.shaper.smoothOptions.lineStyle)) { ForEach(LineStyle.allCases, id: \.self) { Text($0.label).tag($0) } }
            Picker("Line Cap", selection: engine.bind(\.shaper.smoothOptions.lineCap)) { ForEach(LineCap.allCases, id: \.self) { Text($0.label).tag($0) } }
        } else {
            Picker("Fill Style", selection: engine.bind(\.shaper.roughOptions.fillStyle)) { ForEach(FillStyle.allCases, id: \.self) { Text($0.label).tag($0) } }
            Slider(value: engine.bind(\.shaper.roughOptions.hachureAngle), in: -180...180, step: 1) { Text("Hachure Angle") }
        }
        Toggle("Highlight Mode", isOn: engine.bind(\.shaper.highlightMode))
        Toggle("Constrain Ratios", isOn: engine.bind(\.shaper.constraints.enabled))
        if engine.config.shaper.constraints.enabled {
            ForEach(Constraints.Ratio.allCases, id: \.self) { r in
                Toggle(r.label, isOn: Binding(
                    get: { engine.config.shaper.constraints.ratios.contains(r) },
                    set: { on in
                        if on { engine.config.shaper.constraints.ratios.insert(r) } else { engine.config.shaper.constraints.ratios.remove(r) }
                        AppPrefs.shared.penConfig = engine.config
                    }))
            }.padding(.leading)
        }
    }

    @ViewBuilder private var typewriter: some View {
        #if os(macOS)
        let installed = NSFontManager.shared.availableFontFamilies
        #else
        let installed = UIFont.familyNames.sorted()
        #endif
        let families = ["serif", "sans-serif", "monospace"] + installed
        let current = engine.config.typewriter.textStyle.fontFamily
        Picker("Font", selection: engine.bind(\.typewriter.textStyle.fontFamily)) {
            if !families.contains(current) { Text(current).tag(current) }
            ForEach(families, id: \.self) { Text($0).tag($0) }
        }
        LabeledContent("Size") {
            Stepper(value: engine.bind(\.typewriter.textStyle.fontSize), in: 6...400, step: 2) { Text("\(Int(engine.config.typewriter.textStyle.fontSize)) pt").monospacedDigit() }
        }
        HStack {
            Toggle(isOn: Binding(get: { engine.config.typewriter.textStyle.fontWeight >= 700 }, set: { _ in toggle(.bold) })) { Image(systemName: "bold") }
            Toggle(isOn: Binding(get: { engine.config.typewriter.textStyle.fontStyle == .italic }, set: { _ in toggle(.italic) })) { Image(systemName: "italic") }
            Button { toggle(.underline) } label: { Image(systemName: "underline") }
            Button { toggle(.strikethrough) } label: { Image(systemName: "strikethrough") }
        }
        .toggleStyle(.button).buttonStyle(.bordered).labelStyle(.iconOnly)
        Picker("Alignment", selection: engine.bind(\.typewriter.textStyle.alignment)) {
            Image(systemName: "text.alignleft").tag(MnoteCore.TextAlignment.start)
            Image(systemName: "text.aligncenter").tag(MnoteCore.TextAlignment.center)
            Image(systemName: "text.alignright").tag(MnoteCore.TextAlignment.end)
            Image(systemName: "text.justify").tag(MnoteCore.TextAlignment.fill)
        }.pickerStyle(.segmented)
    }

    private func toggle(_ t: TextToggle) {
        engine.toggleTextStyle(t)
        AppPrefs.shared.penConfig = engine.config
    }

    @ViewBuilder private var eraser: some View {
        Picker("Style", selection: engine.bind(\.eraser.style)) {
            Text("Delete Strokes").tag(EraserStyle.trash)
            Text("Split Strokes").tag(EraserStyle.split)
        }
    }

    @ViewBuilder private var selector: some View {
        Picker("Mode", selection: engine.bind(\.selector.style)) { ForEach(SelectorStyle.allCases, id: \.self) { Text($0.title).tag($0) } }
        Toggle("Lock Aspect Ratio", isOn: engine.bind(\.selector.resizeLockAspectRatio))
        let empty = engine.selection.isEmpty
        HStack {
            Button("Select All") { engine.selectAll() }
            Button("Deselect") { engine.deselect() }.disabled(empty)
        }
        HStack {
            Button("Duplicate") { engine.duplicateSelection() }
            Button("Invert Brightness") { engine.invertSelectionBrightness() }
        }.disabled(empty)
        Button("Delete", role: .destructive) { engine.trashSelection() }.disabled(empty)
    }

    @ViewBuilder private var tools: some View {
        Picker("Tool", selection: engine.bind(\.tools.style)) { ForEach(ToolStyle.allCases, id: \.self) { Label($0.title, systemImage: $0.symbol).tag($0) } }
        if engine.config.tools.style == .verticalSpace {
            Toggle("Limit to Page Bottom", isOn: engine.bind(\.tools.verticalSpaceLimitToPageBottom))
            Toggle("Limit to Page Column", isOn: engine.bind(\.tools.verticalSpaceLimitToPageColumn))
        }
    }

    // MARK: Colours and widths

    @ViewBuilder private var colours: some View {
        Section("Colour") {
            ColorPicker("Stroke", selection: Binding(get: { engine.strokeColor.color }, set: { engine.strokeColor = RGBA($0) }), supportsOpacity: true)
            if engine.penStyle == .shaper {
                ColorPicker("Fill", selection: Binding(get: { engine.fillColor.color }, set: { engine.fillColor = RGBA($0) }), supportsOpacity: true)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 26), spacing: 6)], spacing: 6) {
                ForEach(Array(prefs.palette.enumerated()), id: \.offset) { i, c in
                    Button { engine.strokeColor = c } label: {
                        Circle().fill(c.color).frame(width: 22, height: 22).overlay(Circle().strokeBorder(.secondary.opacity(0.5), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .help("Colour \(i + 1) (⌥⌘\(i + 1)). Control-click to replace it with the current colour.")
                    .contextMenu { Button("Replace with Current Colour") { prefs.palette[i] = engine.strokeColor } }
                }
            }
        }
    }

    @ViewBuilder private var widths: some View {
        let key = engine.penStyle.rawValue
        Section("Width") {
            Slider(value: Binding(get: { engine.penWidth }, set: { engine.penWidth = $0 }), in: 0.5...120) { Text("Width") } minimumValueLabel: { Text("") } maximumValueLabel: { Text("\(engine.penWidth, specifier: "%.1f")").monospacedDigit() }
            HStack {
                ForEach(Array((prefs.widthPresets[key] ?? [2, 6, 14]).enumerated()), id: \.offset) { i, w in
                    Button("\(w, specifier: "%g")") { engine.penWidth = w }
                        .help("Control-click to replace this preset with the current width.")
                        .contextMenu { Button("Replace with Current Width") { prefs.widthPresets[key, default: [2, 6, 14]][i] = engine.penWidth } }
                }
            }
        }
    }
}
