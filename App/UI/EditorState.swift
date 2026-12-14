// mnote — GPL-3.0-or-later.
import SwiftUI
#if os(macOS)
import PDFKit
#endif
import UniformTypeIdentifiers
import MnoteCore
import MnoteEngine
import MnoteIO

extension Notification.Name {
    /// Posted by Edit ▸ Find; the search feature listens for it.
    static let mnoteFind = Notification.Name("mnote.find")
    /// Posted by the iPad canvas when a Pencil action asks for the palette; the editor opens the inspector.
    static let mnoteShowInspector = Notification.Name("mnote.showInspector")
}

extension FocusedValues {
    @Entry var mnoteDocument: MnoteDocument?
    @Entry var editor: EditorState?
}

extension PenStyle {
    var title: String {
        switch self {
        case .brush: "Brush"
        case .shaper: "Shaper"
        case .typewriter: "Typewriter"
        case .eraser: "Eraser"
        case .selector: "Selector"
        case .tools: "Tools"
        }
    }
    var symbol: String {
        switch self {
        case .brush: "pencil.tip"
        case .shaper: "square.on.circle"
        case .typewriter: "character.cursor.ibeam"
        case .eraser: "eraser"
        case .selector: "lasso"
        case .tools: "wrench.and.screwdriver"
        }
    }
}

/// Per-window UI state. Published to menu commands through `focusedSceneValue(\.editor, …)`.
@MainActor @Observable
final class EditorState {
    enum Sheet: Identifiable {
        case pdf(URL), exportDocument, exportPages, exportSelection
        var id: String { switch self { case .pdf(let u): "pdf-\(u.path)"; case .exportDocument: "doc"; case .exportPages: "pages"; case .exportSelection: "sel" } }
    }

    let document: MnoteDocument
    var engine: Engine { document.engine }
    var columns = NavigationSplitViewVisibility.automatic
    var showInspector = true
    var focusMode = false { didSet { focusModeChanged() } }
    var sheet: Sheet?
    var confirmClear = false
    var pendingXopp: URL?
    var error: String?
    /// iPadOS: presents the file importer / the move-to-Files sheet (there are no open and save panels).
    var showImporter = false
    var exportedFile: URL?
    @ObservationIgnored private var restore: (NavigationSplitViewVisibility, Bool)?
    @ObservationIgnored var configured = false

    init(document: MnoteDocument) { self.document = document }

    private func focusModeChanged() {
        if focusMode {
            restore = (columns, showInspector)
            columns = .detailOnly
            showInspector = false
        } else if let r = restore {
            (columns, showInspector) = r
        }
    }

    var snap: Bool {
        get { engine.config.snapPositions }
        set { engine.config.snapPositions = newValue; AppPrefs.shared.penConfig = engine.config }
    }

    // MARK: Pens and colours

    func selectPen(_ i: Int) { engine.selectPen(PenStyle.allCases[i]) }
    func applyPalette(_ i: Int) { engine.strokeColor = AppPrefs.shared.palette[i] }

    // MARK: Zoom and pages

    var zoom: Double { engine.camera.zoom }
    func zoom(by factor: Double) { engine.setZoom(zoom * factor) }
    func resetZoom() { engine.setZoom(1) }
    func fitWidth() {
        let c = engine.camera
        guard c.size.width > 0 else { return }
        engine.setZoom(c.size.width / (engine.store.document.config.format.width + 2 * Engine.shadowWidthPx))
        engine.returnToOrigin(viewWidth: engine.camera.size.width)
    }
    func returnToOrigin() { engine.returnToOrigin(viewWidth: engine.camera.size.width) }
    func addPage() { document.editDocument { _ = $0.addPage() } }
    func removePage() { document.editDocument { _ = $0.removePage() } }
    func clearDocument() { engine.clear() }

    // MARK: Import

    static let xoppType = UTType(filenameExtension: "xopp") ?? .data

    static let importTypes: [UTType] = [.pdf, .image, .svg, xoppType]

    func importFiles() {
        #if os(macOS)
        let p = NSOpenPanel()
        p.allowedContentTypes = Self.importTypes
        p.allowsMultipleSelection = true
        guard p.runModal() == .OK else { return }
        p.urls.forEach(importFile)
        #else
        showImporter = true
        #endif
    }

    func importFile(_ url: URL) {
        switch url.pathExtension.lowercased() {
        case "pdf": sheet = .pdf(url)
        case "xopp": pendingXopp = url
        default:
            do {
                let c = engine.camera, z = c.zoom
                let pos = CGPoint(x: c.offset.x / z + 32, y: c.offset.y / z + 32)
                let opts = ResizeOptions(document: engine.store.document, maxViewpoint: CGPoint(x: (c.offset.x + c.size.width) / z, y: (c.offset.y + c.size.height) / z),
                                         restrainToViewport: true, respectBorders: engine.config.respectBorders)
                _ = engine.insertStrokes([try ImageImport.stroke(from: Data(contentsOf: url), at: pos, size: .resize(opts))])
            } catch { self.error = "Could not import \(url.lastPathComponent): \(error.localizedDescription)" }
        }
    }

    #if os(iOS)
    /// File-importer result: copies the picked files out of their security scope, then imports the copies.
    func importPicked(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let e): error = e.localizedDescription
        case .success(let urls):
            for url in urls {
                guard url.startAccessingSecurityScopedResource() else { continue }
                defer { url.stopAccessingSecurityScopedResource() }
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                let copy = dir.appendingPathComponent(url.lastPathComponent)
                do {
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    try FileManager.default.copyItem(at: url, to: copy)
                    importFile(copy)
                } catch { self.error = "Could not import \(url.lastPathComponent): \(error.localizedDescription)" }
            }
        }
    }
    #endif

    func replaceWithXopp() {
        guard let url = pendingXopp else { return }
        pendingXopp = nil
        do {
            document.replaceStore(try XoppImport.store(from: Data(contentsOf: url)))
        } catch { self.error = "Could not import \(url.lastPathComponent): \(error.localizedDescription)" }
    }

    // MARK: Print

    #if os(macOS)
    func printDocument() {
        let store = engine.store
        let title = "mnote"
        Task {
            do {
                var prefs = DocExportPrefs()
                prefs.withPattern = false
                let data = try await Task.detached { try Exporter.exportDocument(store, title: title, prefs: prefs) }.value
                guard let pdf = PDFDocument(data: data), pdf.pageCount > 0,
                      let op = pdf.printOperation(for: nil, scalingMode: .pageScaleDownToFit, autoRotate: true) else {
                    error = "There is nothing to print."
                    return
                }
                if let w = NSApp.keyWindow { op.runModal(for: w, delegate: nil, didRun: nil, contextInfo: nil) } else { op.run() }
            } catch { self.error = "Printing failed: \(error.localizedDescription)" }
        }
    }
    #endif
}

/// The editor that most recently had focus (Settings acts on it).
@MainActor enum ActiveEditor { static weak var state: EditorState? }

extension Engine {
    /// Rnote's document shadow width; the canvas keeps this margin around the page.
    static let shadowWidthPx = 12.0
}
