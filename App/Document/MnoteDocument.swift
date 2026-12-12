// mnote — GPL-3.0-or-later.
import SwiftUI
import UniformTypeIdentifiers
import MnoteCore
import MnoteEngine

extension UTType {
    static let rnote = UTType(exportedAs: "dev.borovas.mnote.rnote")
}

/// Uses the macOS 27 SwiftUI `Document` protocol. Snapshot = `Store` (Sendable value type).
@Observable
final class MnoteDocument: SwiftUI.Document {
    /// FROZEN SEAM: one Engine per open document. UI (WP7) and canvas (WP6) both use it.
    @MainActor let engine = Engine()
    @MainActor var store: Store { engine.store }
    @MainActor init() {}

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
    @MainActor func snapshot(contentType: UTType) async throws -> sending Store { store }
}
