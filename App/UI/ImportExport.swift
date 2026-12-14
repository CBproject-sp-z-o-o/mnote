// mnote — GPL-3.0-or-later.
import SwiftUI
import PDFKit
import UniformTypeIdentifiers
import MnoteCore
import MnoteEngine
import MnoteIO

struct SheetFrame<Content: View>: View {
    let title: String, action: String
    var enabled = true
    var busy = false
    let perform: () -> Void
    @ViewBuilder let content: Content
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            Form { content }.formStyle(.grouped)
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(action) { perform() }.keyboardShortcut(.defaultAction).disabled(!enabled || busy)
            }
            .padding()
        }
        .navigationTitle(title)
        #if os(macOS)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
        #endif
    }
}

struct EditorSheet: View {
    let state: EditorState
    let sheet: EditorState.Sheet
    var body: some View {
        switch sheet {
        case .pdf(let url): PdfImportSheet(state: state, url: url)
        case .exportDocument: ExportDocumentSheet(state: state)
        case .exportPages: ExportPagesSheet(state: state)
        case .exportSelection: ExportSelectionSheet(state: state)
        }
    }
}

// MARK: PDF import (Rnote's import dialog; pages are always imported as bitmaps)

struct PdfImportSheet: View {
    let state: EditorState
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var prefs = PdfImportPrefs()
    @State private var pageCount = 1
    @State private var allPages = true
    @State private var from = 1
    @State private var to = 1
    @State private var password = ""
    @State private var locked = false
    @State private var busy = false

    var body: some View {
        SheetFrame(title: "Import PDF", action: "Import", busy: busy, perform: run) {
            Section("Pages") {
                Toggle("Import all pages", isOn: $allPages)
                if !allPages {
                    Stepper("From page \(from)", value: $from, in: 1...max(pageCount, 1)).onChange(of: from) { to = max(to, from) }
                    Stepper("To page \(to)", value: $to, in: from...max(pageCount, from))
                }
                if locked { SecureField("Password", text: $password) }
            }
            Section("Layout") {
                Slider(value: $prefs.pageWidthPercent, in: 10...200, step: 5) { Text("Page width") } minimumValueLabel: { Text("") } maximumValueLabel: { Text("\(Int(prefs.pageWidthPercent)) %").monospacedDigit() }
                Picker("Page spacing", selection: $prefs.pageSpacing) {
                    Text("Continuous").tag(PdfImportPrefs.PageSpacing.continuous)
                    Text("One per document page").tag(PdfImportPrefs.PageSpacing.onePerDocumentPage)
                }
                Toggle("Adjust document to the PDF", isOn: $prefs.adjustDocument)
            }
            Section {
                Slider(value: $prefs.bitmapScaleFactor, in: 1...4, step: 0.2) { Text("Bitmap scale") } minimumValueLabel: { Text("") } maximumValueLabel: { Text("\(prefs.bitmapScaleFactor, specifier: "%.1f")×").monospacedDigit() }
            } footer: { Text("Pages are imported as bitmap images.") }
        }
        .onAppear {
            if let pdf = PDFDocument(url: url) { pageCount = pdf.pageCount; to = pageCount; locked = pdf.isLocked }
        }
    }

    private func run() {
        busy = true
        var q = prefs
        q.pageRange = allPages ? nil : (from - 1)..<to
        q.password = locked ? password : nil
        let p = q
        let format = state.engine.store.document.config.format
        let url = url
        Task {
            do {
                let imgs = try await Task.detached { try PdfImport.pages(from: Data(contentsOf: url), format: format, prefs: p) }.value
                let engine = state.engine
                if p.adjustDocument, !imgs.isEmpty {
                    var f = format
                    f.width = imgs.map { $0.rectangle.bounds.width }.max() ?? f.width
                    f.height = imgs.map { $0.rectangle.bounds.height }.max() ?? f.height
                    engine.setFormat(f)
                    engine.setLayout(.fixedSize)
                }
                _ = engine.insertStrokes(imgs.map { .bitmapImage($0) }, layer: .document, select: false)
                dismiss()
            } catch IOError.passwordRequired {
                locked = true; busy = false
            } catch IOError.wrongPassword {
                state.error = "The password is wrong."; busy = false
            } catch {
                state.error = "Could not import PDF: \(error.localizedDescription)"; busy = false
            }
        }
    }
}

// MARK: Export

private func appearanceSection(_ bg: Binding<Bool>, _ pattern: Binding<Bool>, _ optimize: Binding<Bool>) -> some View {
    Section("Appearance") {
        Toggle("Include background", isOn: bg)
        Toggle("Include background pattern", isOn: pattern).disabled(!bg.wrappedValue)
        Toggle("Optimize for printing", isOn: optimize)
    }
}

private func imageOptions(_ format: ExportImageFormat, _ scale: Binding<Double>, _ quality: Binding<Int>) -> some View {
    Group {
        if format != .svg {
            Slider(value: scale, in: 0.5...6, step: 0.1) { Text("Bitmap scale") } minimumValueLabel: { Text("") } maximumValueLabel: { Text("\(scale.wrappedValue, specifier: "%.1f")×").monospacedDigit() }
        }
        if format == .jpeg {
            Slider(value: Binding(get: { Double(quality.wrappedValue) }, set: { quality.wrappedValue = Int($0) }), in: 1...100, step: 1) { Text("JPEG quality") } minimumValueLabel: { Text("") } maximumValueLabel: { Text("\(quality.wrappedValue)").monospacedDigit() }
        }
    }
}

private func pageOrderPicker(_ order: Binding<SplitOrder>) -> some View {
    Picker("Page order", selection: order) {
        Text("Row by row").tag(SplitOrder.rowMajor)
        Text("Column by column").tag(SplitOrder.columnMajor)
    }
}

/// macOS: asks where to save. iPadOS: a temporary file that `EditorState.exportedFile` then hands to the move-to-Files sheet.
private func savePanel(_ name: String, ext: String) -> URL? {
    #if os(macOS)
    let p = NSSavePanel()
    p.nameFieldStringValue = name
    if let t = UTType(filenameExtension: ext) { p.allowedContentTypes = [t] }
    p.canCreateDirectories = true
    return p.runModal() == .OK ? p.url : nil
    #else
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent(name)
    #endif
}

private extension EditorState {
    /// Called after an export wrote `url`.
    func exported(_ url: URL) {
        #if os(iOS)
        exportedFile = url
        #endif
    }
}

struct ExportDocumentSheet: View {
    let state: EditorState
    @Environment(\.dismiss) private var dismiss
    @State private var prefs = DocExportPrefs()
    @State private var busy = false

    var body: some View {
        SheetFrame(title: "Export Document", action: "Export…", busy: busy, perform: run) {
            Picker("Format", selection: $prefs.format) { ForEach(DocExportFormat.allCases, id: \.self) { Text($0.rawValue.uppercased()).tag($0) } }
            appearanceSection($prefs.withBackground, $prefs.withPattern, $prefs.optimizePrinting)
            if prefs.format != .svg { Section("Pages") { pageOrderPicker($prefs.pageOrder) } }
        }
    }

    private func run() {
        guard let url = savePanel("Document.\(prefs.format.fileExtension)", ext: prefs.format.fileExtension) else { return }
        busy = true
        let store = state.engine.store, p = prefs, title = url.deletingPathExtension().lastPathComponent
        Task {
            do {
                let data = try await Task.detached { try Exporter.exportDocument(store, title: title, prefs: p) }.value
                try data.write(to: url, options: .atomic)
                state.exported(url)
                dismiss()
            } catch { state.error = "Export failed: \(error.localizedDescription)"; busy = false }
        }
    }
}

struct ExportPagesSheet: View {
    let state: EditorState
    @Environment(\.dismiss) private var dismiss
    @State private var prefs = DocPagesExportPrefs()
    @State private var onConflict = OnConflict.suffix
    @State private var busy = false

    var body: some View {
        SheetFrame(title: "Export Pages", action: "Export…", busy: busy, perform: run) {
            Picker("Format", selection: $prefs.format) { ForEach(ExportImageFormat.allCases, id: \.self) { Text($0.rawValue.uppercased()).tag($0) } }
            imageOptions(prefs.format, $prefs.bitmapScaleFactor, $prefs.jpegQuality)
            appearanceSection($prefs.withBackground, $prefs.withPattern, $prefs.optimizePrinting)
            Section("Pages") {
                pageOrderPicker($prefs.pageOrder)
                Picker("If a file exists", selection: $onConflict) {
                    Text("Add a number").tag(OnConflict.suffix)
                    Text("Replace").tag(OnConflict.overwrite)
                    Text("Skip").tag(OnConflict.skip)
                }
            }
        }
    }

    private func run() {
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Export Here"
        guard panel.runModal() == .OK, let dir = panel.url else { return }
        busy = true
        let store = state.engine.store, p = prefs, policy = onConflict
        Task {
            do {
                try await Task.detached {
                    let pages = try Exporter.exportPages(store, prefs: p)
                    var resolver = ConflictResolver(policy: policy)
                    for (i, d) in pages.enumerated() {
                        let name = Exporter.pageFileName(stem: "Document", index: i, count: pages.count, format: p.format)
                        if let dest = try resolver.resolve(dir.appendingPathComponent(name)) { try d.write(to: dest, options: .atomic) }
                    }
                }.value
                dismiss()
            } catch { state.error = "Export failed: \(error.localizedDescription)"; busy = false }
        }
        #else
        state.error = "Exporting pages as separate files is not available on iPad yet. Export the document instead."
        dismiss()
        #endif
    }
}

struct ExportSelectionSheet: View {
    let state: EditorState
    @Environment(\.dismiss) private var dismiss
    @State private var prefs = SelectionExportPrefs()
    @State private var busy = false

    var body: some View {
        SheetFrame(title: "Export Selection", action: "Export…", enabled: !state.engine.selection.isEmpty, busy: busy, perform: run) {
            Picker("Format", selection: $prefs.format) { ForEach(ExportImageFormat.allCases, id: \.self) { Text($0.rawValue.uppercased()).tag($0) } }
            imageOptions(prefs.format, $prefs.bitmapScaleFactor, $prefs.jpegQuality)
            appearanceSection($prefs.withBackground, $prefs.withPattern, $prefs.optimizePrinting)
            Section("Margin") { Stepper("\(Int(prefs.margin)) px", value: $prefs.margin, in: 0...200, step: 4) }
        }
    }

    private func run() {
        guard let url = savePanel("Selection.\(prefs.format.fileExtension)", ext: prefs.format.fileExtension) else { return }
        busy = true
        let store = state.engine.store, keys = state.engine.selection, p = prefs
        Task {
            do {
                guard let data = try await Task.detached(operation: { try Exporter.exportSelection(store, keys: keys, prefs: p) }).value else { throw IOError.invalid("nothing is selected") }
                try data.write(to: url, options: .atomic)
                state.exported(url)
                dismiss()
            } catch { state.error = "Export failed: \(error.localizedDescription)"; busy = false }
        }
    }
}
