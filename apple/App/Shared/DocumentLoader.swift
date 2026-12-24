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

    /// Parses off the calling actor. A document needing much memory throws `TooLarge`, unless
    /// the user has agreed (`allowLarge`): see `memoryNeeded`.
    @concurrent static func loadAsync(
        data: Data, isRnote: Bool, allowLarge: Bool = false
    ) async throws -> LoadedDocument {
        do {
            let engine = try await EngineDocument.open(
                data: data, kind: isRnote ? .rnote : .xopp, allowLarge: allowLarge)
            return LoadedDocument(engine: engine, data: data, isRnote: isRnote)
        } catch let error as MnoteError where memoryNeeded(error) != nil {
            throw error
        } catch {
            throw unreadable(error)
        }
    }

    /// "about 5 GB", if opening failed only for the memory it needs.
    static func memoryNeeded(_ error: any Error) -> String? {
        guard case MnoteError.TooLarge(_, let bytes) = error else { return nil }
        return "about " + Int64(clamping: bytes).formatted(.byteCount(style: .memory))
    }

    private init(engine: EngineDocument, data: Data, isRnote: Bool) {
        let origin = FileOrigin(sourceFormatVersion: engine.sourceFormatVersion, isRnote: isRnote)
        self.init(engine: engine, gate: SaveGate(origin: origin), data: data)
    }

    init(engine: EngineDocument, gate: SaveGate, data: Data) {
        self.engine = engine
        self.gate = gate
        self.data = data
    }

    /// Blocks the calling thread while the engine parses.
    static func load(data: Data, isRnote: Bool) throws -> LoadedDocument {
        do {
            let engine = try blocking {
                // Only for content which was open already.
                try await EngineDocument.open(
                    data: data, kind: isRnote ? .rnote : .xopp, allowLarge: true)
            }
            return LoadedDocument(engine: engine, data: data, isRnote: isRnote)
        } catch {
            throw unreadable(error)
        }
    }

    private static func unreadable(_ error: any Error) -> CocoaError {
        // What the engine found: too large, damaged, and so on.
        var detail = ""
        if case MnoteError.Load(let message) = error { detail = "\n\nDetails: \(message)" }
        return CocoaError(
            .fileReadCorruptFile,
            userInfo: [
                NSLocalizedDescriptionKey:
                    "The document could not be opened. It may be damaged or not an rnote file.",
                NSLocalizedRecoverySuggestionErrorKey: "Nothing was changed." + detail,
                NSUnderlyingErrorKey: error,
            ])
    }
}

/// Reads a file off the calling actor.
@concurrent nonisolated func fileData(_ url: URL) async -> Data? {
    try? Data(contentsOf: url)
}
