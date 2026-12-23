public import Foundation
public import MnoteEngine

/// What `DocumentSession` needs from the engine. `EngineDocument` is the real one; tests use a fake
/// for what the real one cannot be made to do (crash, fail).
public protocol DocumentEngine: AnyObject, Sendable {
    var events: AsyncStream<EngineEvent> { get }
    var sourceFormatVersion: String? { get }
    func currentState() throws -> UiState
    func saveBytes(fileName: String) async throws -> SaveResult
    func documentConfigJSON() async throws -> String
    @discardableResult func setDocumentConfigJSON(_ json: String) throws -> UInt64
    @discardableResult func undo() -> UInt64
    @discardableResult func redo() -> UInt64
    @discardableResult func setPenStyle(_ style: PenStyle) -> UInt64
    /// A picture of the document, PNG.
    func thumbnailPNG() async -> Data?
}

extension EngineDocument: DocumentEngine {
    public var sourceFormatVersion: String? { handle.sourceFormatVersion() }
    public func currentState() throws -> UiState { try handle.uiState() }
    public func saveBytes(fileName: String) async throws -> SaveResult {
        try await handle.save(fileName: fileName)
    }
    public func documentConfigJSON() async throws -> String { try await handle.documentConfigJson() }
    public func setDocumentConfigJSON(_ json: String) throws -> UInt64 {
        try handle.setDocumentConfigJson(json: json)
    }
    public func undo() -> UInt64 { handle.undo() }
    public func redo() -> UInt64 { handle.redo() }
    public func setPenStyle(_ style: PenStyle) -> UInt64 { handle.setPenStyle(style: style) }
    public func thumbnailPNG() async -> Data? {
        try? await handle.thumbnail(maxPx: 1600, page: nil)
    }
}
