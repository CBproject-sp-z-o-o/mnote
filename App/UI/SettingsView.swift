// mnote — GPL-3.0-or-later.
import SwiftUI
import MnoteCore
import MnoteEngine

struct SettingsView: View {
    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") { GeneralSettings() }
            Tab("Document", systemImage: "doc") { DocumentDefaultsSettings() }
            Tab("Input", systemImage: "pencil.tip.crop.circle") { InputSettings() }
            #if os(macOS)
            Tab("Workspaces", systemImage: "folder") { WorkspaceSettings() }
            #endif
        }
        #if os(macOS)
        .frame(width: 560, height: 520)
        #endif
    }
}

/// Edits the persisted pen config and the open document's engine alike.
@MainActor private func setPref<T>(_ kp: WritableKeyPath<PenConfig, T>) -> Binding<T> {
    Binding {
        AppPrefs.shared.penConfig[keyPath: kp]
    } set: {
        AppPrefs.shared.penConfig[keyPath: kp] = $0
        ActiveEditor.state?.engine.config[keyPath: kp] = $0
    }
}

private struct GeneralSettings: View {
    @AppStorage("drawingCursor") private var drawingCursor = true
    @AppStorage("showScrollbars") private var showScrollbars = true
    @State private var prefs = AppPrefs.shared

    var body: some View {
        let _ = prefs.penConfig
        Form {
            Section("Pen") {
                Toggle("Play pen sounds", isOn: setPref(\.penSounds))
                Toggle("Snap positions to the grid", isOn: setPref(\.snapPositions))
                Toggle("Keep imported content inside page borders", isOn: setPref(\.respectBorders))
            }
            Section("Canvas") {
                #if os(macOS)
                Toggle("Show drawing cursor", isOn: $drawingCursor)
                Toggle("Show scrollbars", isOn: $showScrollbars)
                #else
                Toggle("Show brush size under a hovering Pencil", isOn: $drawingCursor)
                #endif
            }
        }
        .formStyle(.grouped)
    }
}

private struct DocumentDefaultsSettings: View {
    @State private var draft = AppPrefs.shared.docDefaults

    var body: some View {
        VStack(spacing: 0) {
            DocumentSettingsForm(config: $draft)
            HStack {
                Spacer()
                Button("Apply to Current Document") { if let e = ActiveEditor.state { e.document.editDocument { draft.apply(to: $0) } } }
                    .disabled(ActiveEditor.state == nil)
                Button("Save as Default for New Documents") { AppPrefs.shared.docDefaults = draft }
                    .disabled(draft == AppPrefs.shared.docDefaults)
            }
            .padding()
        }
    }
}

private struct InputSettings: View {
    @AppStorage("blockPinchZoom") private var blockPinchZoom = false
    #if os(iOS)
    /// Off: Apple Pencil draws, fingers scroll and zoom.
    @AppStorage("drawWithFinger") private var drawWithFinger = false
    #endif
    @State private var prefs = AppPrefs.shared

    private static let titles: [(ShortcutKey, String)] = [
        (.stylusPrimaryButton, "Stylus primary button"), (.stylusSecondaryButton, "Stylus secondary button"),
        (.mouseSecondaryButton, "Mouse secondary button"), (.keyboardCtrlSpace, "Control-Space"),
    ]

    private func action(_ key: ShortcutKey) -> (style: PenStyle, mode: ShortcutMode) {
        if case .changePenStyle(let s, let m)? = AppPrefs.shared.penConfig.shortcuts[key] { return (s, m) }
        return (.brush, .disabled)
    }

    private func shortcut(_ key: ShortcutKey, style: Bool) -> Binding<String> {
        Binding {
            style ? action(key).style.rawValue : action(key).mode.rawValue
        } set: { v in
            let a = action(key)
            let new = ShortcutAction.changePenStyle(style: style ? PenStyle(rawValue: v) ?? a.style : a.style, mode: style ? a.mode : ShortcutMode(rawValue: v) ?? a.mode)
            AppPrefs.shared.penConfig.shortcuts[key] = new
            ActiveEditor.state?.engine.config.shortcuts[key] = new
        }
    }

    var body: some View {
        let _ = prefs.penConfig
        Form {
            ForEach(Self.titles, id: \.0) { key, title in
                Section(title) {
                    Picker("Pen", selection: shortcut(key, style: true)) { ForEach(PenStyle.allCases, id: \.self) { Label($0.title, systemImage: $0.symbol).tag($0.rawValue) } }
                    Picker("Mode", selection: shortcut(key, style: false)) {
                        Text("Temporary (while held)").tag(ShortcutMode.temporary.rawValue)
                        Text("Permanent").tag(ShortcutMode.permanent.rawValue)
                        Text("Toggle").tag(ShortcutMode.toggle.rawValue)
                        Text("Disabled").tag(ShortcutMode.disabled.rawValue)
                    }
                }
            }
            Section("Pen Mode") {
                Picker("Pen tip", selection: setPref(\.penModePenStyle)) { ForEach(PenStyle.allCases, id: \.self) { Label($0.title, systemImage: $0.symbol).tag($0) } }
                Picker("Eraser end", selection: setPref(\.penModeEraserStyle)) { ForEach(PenStyle.allCases, id: \.self) { Label($0.title, systemImage: $0.symbol).tag($0) } }
                Toggle("Lock pen mode (the eraser end draws)", isOn: setPref(\.lockPen))
                Toggle("Lock eraser mode (all input erases)", isOn: setPref(\.lockEraser))
            }
            Section("Drawing") {
                Picker("Default pressure curve", selection: Binding(get: { AppPrefs.shared.penConfig.brush.solidOptions.pressureCurve }, set: { c in
                    AppPrefs.shared.penConfig.brush.solidOptions.pressureCurve = c
                    AppPrefs.shared.penConfig.brush.texturedOptions.pressureCurve = c
                    AppPrefs.shared.penConfig.shaper.smoothOptions.pressureCurve = c
                })) { ForEach(PressureCurve.allCases, id: \.self) { Text($0.label).tag($0) } }
                Toggle("Block pinch to zoom", isOn: $blockPinchZoom)
                #if os(iOS)
                Toggle("Draw with a finger", isOn: $drawWithFinger)
                #endif
            }
        }
        .formStyle(.grouped)
    }
}
