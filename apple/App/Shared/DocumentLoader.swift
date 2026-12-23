import Foundation
import MnoteCore
import MnoteEngine
import UniformTypeIdentifiers

nonisolated enum DocumentTypes {
    static let rnote = "com.github.flxzt.rnote.document"
    static let xopp = "org.xournalpp.xournalpp.document"
}

/// A file, read into an engine.
nonisolated struct LoadedDocument: Sendable {
    let engine: EngineDocument
    let gate: SaveGate
    let data: Data

    /// Blocks the calling thread while the engine parses.
    static func load(data: Data, isRnote: Bool) throws -> LoadedDocument {
        do {
            let engine = try blocking {
                try await EngineDocument.open(data: data, kind: isRnote ? .rnote : .xopp)
            }
            let origin = FileOrigin(
                sourceFormatVersion: engine.sourceFormatVersion, isRnote: isRnote)
            return LoadedDocument(engine: engine, gate: SaveGate(origin: origin), data: data)
        } catch {
            throw CocoaError(
                .fileReadCorruptFile,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "The document could not be opened. It may be damaged or not an rnote file.",
                    NSLocalizedRecoverySuggestionErrorKey: "Nothing was changed.",
                    NSUnderlyingErrorKey: error,
                ])
        }
    }
}
