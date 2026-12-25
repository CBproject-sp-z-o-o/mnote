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
        documentJSON = Self.stored(at: url, over: builtIn) ?? builtIn
    }

    public nonisolated static func engineBuiltIn() -> String {
        let all = EngineCore().defaultConfigJson()
        return JSONObject(all).flatMap { $0.object("document")?.string } ?? "{}"
    }

    /// The stored values over the built-in ones: a missing or wrong key does not cost the others.
    private nonisolated static func stored(at url: URL, over builtIn: String) -> String? {
        guard let data = try? Data(contentsOf: url),
            let object = JSONObject(String(decoding: data, as: UTF8.self)),
            let model = JSONObject(builtIn)
        else { return nil }
        return model.merging(object).string
    }

    /// Take over what another instance of the app has written meanwhile.
    public func refresh() {
        if let stored = Self.stored(at: url, over: builtIn), stored != documentJSON {
            documentJSON = stored
        }
    }

    /// The config for `EngineDocument(configJSON:)`.
    public var newDocumentConfigJSON: String {
        refresh()
        return #"{"document":\#(documentJSON)}"#
    }

    public var document: JSONObject { JSONObject(documentJSON) ?? JSONObject() }

    /// "Use this document's settings as default".
    public func use(documentJSON json: String) {
        guard let object = JSONObject(json), let model = JSONObject(builtIn), object.matches(model)
        else { return }
        locked { store(json) }
    }

    /// Change single values, e.g. from the settings pane. Applied to the latest stored values.
    public func update(_ change: (inout JSONObject) -> Void) {
        locked {
            refresh()
            var object = document
            change(&object)
            store(object.string)
        }
    }

    public func reset() {
        locked { store(builtIn) }
    }

    /// Against other instances of the app.
    private func locked(_ body: () -> Void) {
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(url.path(percentEncoded: false) + ".lock", O_CREAT | O_RDWR, 0o644)
        if fd >= 0 { flock(fd, LOCK_EX) }
        defer { if fd >= 0 { close(fd) } }
        body()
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
}
