// mnote — GPL-3.0-or-later.
import SwiftUI
import UniformTypeIdentifiers
import MnoteCore
import MnoteEngine

extension UTType {
    static let rnote = UTType(exportedAs: "dev.borovas.mnote.rnote")
}

/// Uses the macOS/iPadOS 27 SwiftUI `Document` protocol. Snapshot = `Store` (Sendable value type).
@Observable
final class MnoteDocument: SwiftUI.Document {
    /// FROZEN SEAM: one Engine per open document. UI (WP7) and canvas (WP6) both use it.
    @MainActor let engine = Engine()
    @MainActor var store: Store { engine.store }
    @MainActor init() {}
    /// Set by the editor view; used for undoable document-level edits made by the chrome.
    @MainActor @ObservationIgnored var undoManager: UndoManager?

    /// Undoable change to format/background/layout/pages (engine history covers strokes only).
    @MainActor func editDocument(_ change: (Engine) -> Void) {
        let old = engine.store.document
        change(engine)
        undoManager?.registerUndo(withTarget: self) { $0.restoreDocument(old) }
    }

    @MainActor private func restoreDocument(_ doc: MnoteCore.Document) {
        let cur = engine.store.document
        engine.setFormat(doc.config.format)
        engine.setBackground(doc.config.background)
        engine.setLayout(doc.config.layout)
        while engine.store.document.height < doc.height - 0.5, engine.addPage() {}
        while engine.store.document.height > doc.height + 0.5, engine.removePage() {}
        undoManager?.registerUndo(withTarget: self) { $0.restoreDocument(cur) }
    }

    /// Whole-content replacement (e.g. .xopp import); undo reloads the previous content.
    @MainActor func replaceStore(_ new: Store) {
        let old = engine.store
        engine.load(new)
        undoManager?.registerUndo(withTarget: self) { $0.replaceStore(old) }
    }

    static var readableContentTypes: [UTType] { [.rnote] }

    struct Reader: DocumentReader {
        @concurrent func read(from source: sending URL, progress: consuming Subprogress) async throws -> sending Store {
            try RnoteFile.decode(Data(contentsOf: source))
        }
    }

    struct Writer: DocumentWriter {
        @concurrent func write(snapshot: sending Store, to destination: sending URL, previous: sending Store?, progress: consuming Subprogress) async throws {
            try RnoteFile.encode(snapshot).write(to: destination, options: .atomic)
        }
    }

    func reader(configuration: sending ReadConfiguration) -> sending Reader { Reader() }
    func writer(configuration: sending WriteConfiguration) -> sending Writer { Writer() }
    @MainActor func apply(snapshot: sending Store, previous: sending Store?) async throws { engine.load(snapshot) }
    @MainActor func snapshot(contentType: UTType) async throws -> sending Store {
        #if os(macOS)
        SaveGuard.snapshotTaken()
        #endif
        return store
    }
}
