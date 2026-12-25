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
        /// `contentHash` of the file the content is based on.
        public var baseHash: String?

        public init(
            id: UUID, name: String, filePath: String? = nil, bookmark: Data? = nil,
            gate: SaveGate = SaveGate(), date: Date = .now, baseHash: String? = nil
        ) {
            self.baseHash = baseHash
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

    /// Outside the drafts folder, which may be what cannot be written.
    private var superseded: URL {
        directory.deletingLastPathComponent()
            .appending(path: "\(directory.lastPathComponent)-superseded", directoryHint: .isDirectory)
    }

    private func marker(_ draft: URL) -> URL {
        superseded.appending(path: draft.deletingPathExtension().lastPathComponent)
    }

    /// Whether this very file is one which should have been removed.
    private func isSuperseded(_ url: URL) -> Bool {
        guard let mark = try? Data(contentsOf: marker(url)), let data = try? Data(contentsOf: url)
        else { return false }
        return mark == Data(contentHash(data).utf8)
    }

    private func read(_ url: URL) -> Draft? {
        if isSuperseded(url) { return nil }
        guard let data = try? Data(contentsOf: url), data.count > 4 else { return nil }
        let length = data.prefix(4).reversed().reduce(0) { $0 << 8 | Int($1) }
        guard length > 0, data.count > 4 + length,
            let info = try? JSONDecoder().decode(
                Draft.Info.self, from: data.dropFirst(4).prefix(length))
        else { return nil }
        return Draft(info: info, data: Data(data.dropFirst(4 + length)))
    }

    /// Held while a document uses the draft, also against other instances of the app; the
    /// system releases it when the process dies.
    public func claim(_ id: UUID) -> DraftClaim? {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return DraftClaim(directory.appending(path: "\(id.uuidString).lock"))
    }

    /// Drafts no running document uses, newest first.
    public func orphans() -> [Draft] {
        all().filter { claim($0.id) != nil }
    }

    /// Files which cannot be read are set aside, and only deleted after 30 days.
    public func quarantineUnreadable(now: Date = .now) {
        let unreadable = directory.appending(path: "Unreadable", directoryHint: .isDirectory)
        for file in files(in: directory) where file.pathExtension == "draft" && isSuperseded(file) {
            try? FileManager.default.removeItem(at: file)
        }
        for mark in files(in: superseded) {
            let draft = directory.appending(path: "\(mark.lastPathComponent).draft")
            if !FileManager.default.fileExists(atPath: draft.path(percentEncoded: false)) {
                try? FileManager.default.removeItem(at: mark)
            }
        }
        for file in files(in: directory)
        where file.pathExtension == "draft" && !isSuperseded(file) && read(file) == nil {
            let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent)
            // Another instance may be using it.
            if let id, claim(id) == nil { continue }
            try? FileManager.default.createDirectory(
                at: unreadable, withIntermediateDirectories: true)
            var moved = unreadable.appending(path: "\(UUID().uuidString).draft")
            guard (try? FileManager.default.moveItem(at: file, to: moved)) != nil else { continue }
            // The 30 days count from now, not from when the file was written.
            var values = URLResourceValues()
            values.contentModificationDate = now
            try? moved.setResourceValues(values)
        }
        for file in files(in: directory) where file.pathExtension == "lock" {
            let draft = file.deletingPathExtension().appendingPathExtension("draft")
            guard !FileManager.default.fileExists(atPath: draft.path(percentEncoded: false)),
                let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                claim(id) != nil
            else { continue }
            try? FileManager.default.removeItem(at: file)
        }
        for file in files(in: unreadable) {
            let date = try? file.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate
            if let date, now.timeIntervalSince(date) > 30 * 86400 {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    private func files(in directory: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)) ?? []
    }

    /// Newest first.
    public func all() -> [Draft] {
        return files(in: directory).filter { $0.pathExtension == "draft" }
            .compactMap { read($0) }
            .sorted { $0.info.date > $1.info.date }
    }

    /// A draft which cannot be removed is recorded as out of date, so that it is never used.
    public func remove(_ id: UUID) {
        let file = url(id)
        try? FileManager.default.removeItem(at: file)
        guard let data = try? Data(contentsOf: file) else { return }
        try? AtomicFile.write(Data(contentHash(data).utf8), to: marker(file))
    }
}

public final class DraftClaim: Sendable {
    private let descriptor: Int32

    init?(_ url: URL) {
        let path = url.path(percentEncoded: false)
        let fd = open(path, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { return nil }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            return nil
        }
        descriptor = fd
    }

    deinit { close(descriptor) }
}
