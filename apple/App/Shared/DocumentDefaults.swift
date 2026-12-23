import MnoteCore
import MnoteEngine
import SwiftUI

extension DocumentSession {
    /// "Use this document's settings as default".
    func useAsDefault(_ defaults: DefaultsStore = .shared) async {
        do {
            defaults.use(documentJSON: try await engine.documentConfigJSON())
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// Background colour and pattern of a `DocumentConfig`.
nonisolated struct BackgroundSettings: Equatable {
    var color: Color.Resolved
    var pattern: String
    var patternColor: Color.Resolved

    static let patterns = [
        ("none", "None"), ("lines", "Lines"), ("grid", "Grid"), ("dots", "Dots"),
        ("isometric_grid", "Isometric Grid"), ("isometric_dots", "Isometric Dots"),
    ]

    init(_ document: JSONObject) {
        let background = document.object("background") ?? JSONObject()
        func color(_ key: String) -> Color.Resolved {
            let c = background.object(key) ?? JSONObject()
            return Color.Resolved(
                colorSpace: .sRGB, red: Float(c[double: "r"] ?? 1), green: Float(c[double: "g"] ?? 1),
                blue: Float(c[double: "b"] ?? 1), opacity: Float(c[double: "a"] ?? 1))
        }
        self.color = color("color")
        self.patternColor = color("pattern_color")
        self.pattern = background[string: "pattern"] ?? "dots"
    }

    func apply(to document: inout JSONObject) {
        var background = document[object: "background"] ?? JSONObject()
        func object(_ c: Color.Resolved) -> JSONObject {
            var o = JSONObject()
            o[double: "r"] = Double(c.red)
            o[double: "g"] = Double(c.green)
            o[double: "b"] = Double(c.blue)
            o[double: "a"] = Double(c.opacity)
            return o
        }
        background[object: "color"] = object(color)
        background[object: "pattern_color"] = object(patternColor)
        background[string: "pattern"] = pattern
        document[object: "background"] = background
    }
}

/// The "New Documents" settings.
struct NewDocumentSettingsView: View {
    @Environment(\.self) private var environment
    private let defaults = DefaultsStore.shared

    var body: some View {
        Form {
            Section("Background of New Documents") {
                ColorPicker("Colour", selection: color(\.color), supportsOpacity: false)
                Picker("Pattern", selection: pattern) {
                    ForEach(BackgroundSettings.patterns, id: \.0) { Text($0.1).tag($0.0) }
                }
                ColorPicker("Pattern Colour", selection: color(\.patternColor))
            }
            Section {
                Button("Reset to Built-in Settings") { defaults.reset() }
            }
            if let error = defaults.writeError {
                Text("Not saved: \(error)").foregroundStyle(.red)
            }
        }
        .formStyle(.grouped)
    }

    private func change(_ body: (inout BackgroundSettings) -> Void) {
        var settings = BackgroundSettings(defaults.document)
        body(&settings)
        defaults.update { settings.apply(to: &$0) }
    }

    private var pattern: Binding<String> {
        Binding(
            get: { BackgroundSettings(defaults.document).pattern },
            set: { new in change { $0.pattern = new } })
    }

    private func color(_ path: WritableKeyPath<BackgroundSettings, Color.Resolved>)
        -> Binding<Color>
    {
        Binding(
            get: { Color(BackgroundSettings(defaults.document)[keyPath: path]) },
            set: { new in
                let resolved = new.resolve(in: environment)
                change { $0[keyPath: path] = resolved }
            })
    }
}
