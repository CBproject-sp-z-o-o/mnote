public import Foundation
import MnoteEngine
public import Observation

/// The configuration of new documents. One instance per app, shared by all windows.
///
/// Only the calls here change it; opening or editing a document never does.
@MainActor @Observable
public final class DefaultsStore {
    public static let shared = DefaultsStore(url: AppDirectories.defaults)

    /// JSON of the engine's `DocumentConfig`.
    public private(set) var documentJSON: String
    /// Why the last change could not be written.
    public private(set) var writeError: String?

    @ObservationIgnored private let url: URL
    @ObservationIgnored private let builtIn: String

    public init(url: URL, builtIn: String = DefaultsStore.engineBuiltIn()) {
        self.url = url
        self.builtIn = builtIn
        let stored = try? Data(contentsOf: url)
        documentJSON = stored.flatMap { Self.validated($0, against: builtIn) } ?? builtIn
    }

    public nonisolated static func engineBuiltIn() -> String {
        let all = EngineCore().defaultConfigJson()
        return JSONObject(all).flatMap { $0.object("document")?.string } ?? "{}"
    }

    /// The config for `EngineDocument(configJSON:)`.
    public var newDocumentConfigJSON: String { #"{"document":\#(documentJSON)}"# }

    public var document: JSONObject { JSONObject(documentJSON) ?? JSONObject() }

    /// "Use this document's settings as default".
    public func use(documentJSON json: String) {
        guard let valid = Self.validated(Data(json.utf8), against: builtIn) else { return }
        store(valid)
    }

    /// Change single values, e.g. from the settings pane.
    public func update(_ change: (inout JSONObject) -> Void) {
        var object = document
        change(&object)
        use(documentJSON: object.string)
    }

    public func reset() {
        store(builtIn)
    }

    private func store(_ json: String) {
        documentJSON = json
        do {
            try AtomicFile.write(Data(json.utf8), to: url)
            writeError = nil
        } catch {
            writeError = error.localizedDescription
        }
    }

    /// Every key of the built-in config must be there with a value of the same kind,
    /// else the whole data is taken as corrupt.
    private nonisolated static func validated(_ data: Data, against builtIn: String) -> String? {
        guard let json = String(data: data, encoding: .utf8), let object = JSONObject(json),
            let model = JSONObject(builtIn), object.matches(model)
        else { return nil }
        return json
    }
}
