public import Foundation

/// Unsaved content of one document, kept until a confirmed save or an explicit discard.
public struct Draft: Sendable, Equatable, Identifiable {
    public struct Info: Codable, Sendable, Equatable {
        public var id: UUID
        public var name: String
        /// The file the document belongs to, nil if it was never saved.
        public var filePath: String?
        /// Security-scoped bookmark of it, for the sandbox.
        public var bookmark: Data?
        public var gate: SaveGate
        public var date: Date

        public init(
            id: UUID, name: String, filePath: String? = nil, bookmark: Data? = nil,
            gate: SaveGate = SaveGate(), date: Date = .now
        ) {
            self.id = id
            self.name = name
            self.filePath = filePath
            self.bookmark = bookmark
            self.gate = gate
            self.date = date
        }
    }

    public var info: Info
    public var data: Data
    public var id: UUID { info.id }
}

/// Drafts on disk, one file each: the length of the info, the info as JSON, the `.rnote` bytes.
/// One file, so info and content can never disagree.
public struct DraftStore: Sendable {
    public let directory: URL

    public init(directory: URL = AppDirectories.drafts) {
        self.directory = directory
    }

    private func url(_ id: UUID) -> URL {
        directory.appending(path: "\(id.uuidString).draft")
    }

    public func write(_ draft: Draft) throws {
        let info = try JSONEncoder().encode(draft.info)
        var out = Data(capacity: 4 + info.count + draft.data.count)
        withUnsafeBytes(of: UInt32(info.count).littleEndian) { out.append(contentsOf: $0) }
        out.append(info)
        out.append(draft.data)
        try AtomicFile.write(out, to: url(draft.id))
    }

    public func read(_ id: UUID) -> Draft? { read(url(id)) }

    private func read(_ url: URL) -> Draft? {
        guard let data = try? Data(contentsOf: url), data.count > 4 else { return nil }
        let length = data.prefix(4).reversed().reduce(0) { $0 << 8 | Int($1) }
        guard length > 0, data.count > 4 + length,
            let info = try? JSONDecoder().decode(
                Draft.Info.self, from: data.dropFirst(4).prefix(length))
        else { return nil }
        return Draft(info: info, data: Data(data.dropFirst(4 + length)))
    }

    /// Newest first.
    public func all() -> [Draft] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "draft" }
            .compactMap { read($0) }
            .sorted { $0.info.date > $1.info.date }
    }

    public func remove(_ id: UUID) {
        try? FileManager.default.removeItem(at: url(id))
    }
}
