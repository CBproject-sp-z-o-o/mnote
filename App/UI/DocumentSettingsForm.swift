// mnote — GPL-3.0-or-later.
import SwiftUI
import MnoteCore

/// Page format, layout and background; shared by the toolbar popover and the Settings tab.
struct DocumentSettingsForm: View {
    @Binding var config: DocDefaults
    @State private var unit = Unit.px

    enum Unit: String, CaseIterable {
        case px, mm, cm
        func fromPx(_ v: Double, dpi: Double) -> Double { switch self { case .px: v; case .mm: v / dpi * 25.4; case .cm: v / dpi * 2.54 } }
        func toPx(_ v: Double, dpi: Double) -> Double { switch self { case .px: v; case .mm: v / 25.4 * dpi; case .cm: v / 2.54 * dpi } }
    }

    static let presets: [(name: String, w: Double, h: Double)] = [
        ("A6", 105, 148), ("A5", 148, 210), ("A4", 210, 297), ("A3", 297, 420), ("A2", 420, 594),
        ("US Letter", 215.9, 279.4), ("US Legal", 215.9, 355.6),
    ]
    private static let custom = "Custom"

    private var preset: Binding<String> {
        Binding {
            let (lo, hi) = (min(config.width, config.height), max(config.width, config.height))
            return Self.presets.first { abs(Unit.mm.toPx($0.w, dpi: config.dpi) - lo) < 1.5 && abs(Unit.mm.toPx($0.h, dpi: config.dpi) - hi) < 1.5 }?.name ?? Self.custom
        } set: { name in
            guard let p = Self.presets.first(where: { $0.name == name }) else { return }
            let (w, h) = (Unit.mm.toPx(p.w, dpi: config.dpi), Unit.mm.toPx(p.h, dpi: config.dpi))
            (config.width, config.height) = config.landscape ? (h, w) : (w, h)
        }
    }

    private var landscape: Binding<Bool> {
        Binding { config.landscape } set: { if $0 != config.landscape { (config.width, config.height) = (config.height, config.width) } }
    }

    private func size(_ get: @escaping () -> Double, _ set: @escaping (Double) -> Void) -> Binding<Double> {
        Binding { (unit.fromPx(get(), dpi: config.dpi) * 100).rounded() / 100 } set: { set(max(unit.toPx($0, dpi: config.dpi), 1)) }
    }

    var body: some View {
        Form {
            Section("Page Format") {
                Picker("Format", selection: preset) {
                    ForEach(Self.presets, id: \.name) { Text($0.name).tag($0.name) }
                    Text(Self.custom).tag(Self.custom)
                }
                Picker("Orientation", selection: landscape) {
                    Label("Portrait", systemImage: "rectangle.portrait").tag(false)
                    Label("Landscape", systemImage: "rectangle").tag(true)
                }.pickerStyle(.segmented)
                Picker("Unit", selection: $unit) { ForEach(Unit.allCases, id: \.self) { Text($0.rawValue).tag($0) } }.pickerStyle(.segmented)
                LabeledContent("Width") { TextField("Width", value: size({ config.width }, { config.width = $0 }), format: .number).labelsHidden().multilineTextAlignment(.trailing).frame(width: 90) }
                LabeledContent("Height") { TextField("Height", value: size({ config.height }, { config.height = $0 }), format: .number).labelsHidden().multilineTextAlignment(.trailing).frame(width: 90) }
                LabeledContent("Resolution (dpi)") { TextField("dpi", value: $config.dpi, format: .number).labelsHidden().multilineTextAlignment(.trailing).frame(width: 90) }
            }
            Section("Layout") {
                Picker("Layout", selection: Binding(get: { config.layoutValue }, set: { config.layoutValue = $0 })) {
                    Text("Fixed Size").tag(MnoteCore.Layout.fixedSize)
                    Text("Continuous Vertical").tag(MnoteCore.Layout.continuousVertical)
                    Text("Semi-Infinite").tag(MnoteCore.Layout.semiInfinite)
                    Text("Infinite").tag(MnoteCore.Layout.infinite)
                }
            }
            Section("Background") {
                ColorPicker("Colour", selection: Binding(get: { config.background.color }, set: { config.background = RGBA($0) }), supportsOpacity: false)
                Picker("Pattern", selection: Binding(get: { config.patternValue }, set: { config.patternValue = $0 })) {
                    ForEach(PatternStyle.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                if config.patternValue != .none {
                    Stepper("Pattern width \(Int(config.patternWidth)) px", value: $config.patternWidth, in: 4...400, step: 2)
                    Stepper("Pattern height \(Int(config.patternHeight)) px", value: $config.patternHeight, in: 4...400, step: 2)
                    ColorPicker("Pattern colour", selection: Binding(get: { config.patternColor.color }, set: { config.patternColor = RGBA($0) }), supportsOpacity: true)
                }
            }
            Section("Page Borders") {
                Toggle("Show borders", isOn: $config.showBorders)
                ColorPicker("Border colour", selection: Binding(get: { config.borderColor.color }, set: { config.borderColor = RGBA($0) }), supportsOpacity: false)
                Toggle("Show origin indicator", isOn: $config.showOriginIndicator)
            }
        }
        .formStyle(.grouped)
    }
}
