// mnote — GPL-3.0-or-later.
import SwiftUI
import MnoteEngine

/// Rnote's shortcut table mapped to macOS (Ctrl → Cmd); on iPadOS the same commands appear in the hardware keyboard's shortcut overlay.
struct MnoteCommands: Commands {
    @FocusedValue(\.editor) private var ed

    var body: some Commands {
        #if os(macOS)
        CommandGroup(replacing: .appInfo) {
            Button("About mnote") { AboutPanel.show() }
        }
        #endif
        CommandGroup(replacing: .importExport) {
            Button("Import…") { ed?.importFiles() }.keyboardShortcut("i", modifiers: [.command, .shift]).disabled(ed == nil)
            Menu("Export") {
                Button("Document…") { ed?.sheet = .exportDocument }.keyboardShortcut("e", modifiers: [.command, .shift])
                #if os(macOS)
                Button("Pages…") { ed?.sheet = .exportPages }
                #endif
                Button("Selection…") { ed?.sheet = .exportSelection }.disabled(ed?.engine.selection.isEmpty ?? true)
            }.disabled(ed == nil)
        }
        #if os(macOS)
        CommandGroup(replacing: .printItem) {
            Button("Print…") { ed?.printDocument() }.keyboardShortcut("p").disabled(ed == nil)
        }
        #endif
        CommandGroup(after: .textEditing) {
            Button("Find…") { NotificationCenter.default.post(name: .mnoteFind, object: ed?.document) }.keyboardShortcut("f").disabled(ed == nil)
        }
        CommandGroup(after: .toolbar) {
            Button("Show or Hide Inspector") { ed?.showInspector.toggle() }.keyboardShortcut("i", modifiers: [.command, .option]).disabled(ed == nil)
            Button((ed?.focusMode ?? false) ? "Exit Focus Mode" : "Enter Focus Mode") { ed?.focusMode.toggle() }
                .keyboardShortcut("f", modifiers: [.command, .shift]).disabled(ed == nil)
            Divider()
            Button("Zoom In") { ed?.zoom(by: 1.25) }.keyboardShortcut("+").disabled(ed == nil)
            Button("Zoom Out") { ed?.zoom(by: 0.8) }.keyboardShortcut("-").disabled(ed == nil)
            Button("Actual Size") { ed?.resetZoom() }.keyboardShortcut("0").disabled(ed == nil)
            Button("Zoom to Fit Width") { ed?.fitWidth() }.keyboardShortcut("9").disabled(ed == nil)
            Button("Return to Origin") { ed?.returnToOrigin() }.keyboardShortcut("0", modifiers: [.command, .shift]).disabled(ed == nil)
        }
        CommandMenu("Pen") {
            ForEach(Array(PenStyle.allCases.enumerated()), id: \.offset) { i, style in
                Button(style.title) { ed?.selectPen(i) }.keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: .command)
            }
            Divider()
            Menu("Palette Colour") {
                ForEach(0..<9, id: \.self) { i in
                    Button("Colour \(i + 1)") { ed?.applyPalette(i) }.keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: [.command, .option])
                }
            }
            Divider()
            Toggle("Snap to Grid", isOn: Binding(get: { ed?.snap ?? false }, set: { ed?.snap = $0 })).keyboardShortcut("p", modifiers: [.command, .shift])
        }
        CommandMenu("Document") {
            Button("Add Page") { ed?.addPage() }.keyboardShortcut("a", modifiers: [.command, .shift])
            Button("Remove Page") { ed?.removePage() }.keyboardShortcut("r", modifiers: [.command, .shift])
            Divider()
            Button("Clear Document…") { ed?.confirmClear = true }.keyboardShortcut("l")
        }
    }
}

#if os(macOS)
enum AboutPanel {
    @MainActor static func show() {
        let credits = """
        Based on Rnote by The Rnote Authors (GPL-3.0-or-later).
        https://github.com/flxzt/rnote

        Pen sounds:
        "Pencil, Writing, Close, A" by InspectorJ (freesound.org), CC-BY 3.0
        "Typewriter Machine" by KVProds (freesound.org), CC0 1.0
        "Typewriter bell & carriage reset" by knufds (freesound.org), CC0 1.0
        Marker sounds, CC0 1.0

        Rough shapes follow Rough.js (MIT). Stroke smoothing follows ink-stroke-modeler (Google, Apache-2.0).
        """
        let text = NSAttributedString(string: credits, attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.labelColor])
        NSApp.orderFrontStandardAboutPanel(options: [.credits: text])
    }
}
#endif
