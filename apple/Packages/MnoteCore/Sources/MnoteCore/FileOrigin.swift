/// Where a document's content came from, which decides whether its file may be rewritten.
public enum FileOrigin: Equatable, Sendable, Codable {
    /// New, or written by this engine version or a newer one.
    case current
    /// Written by rnote 0.14 or earlier: never rewritten before the user chose how.
    case olderRnote(version: String)
    /// Another format (.xopp): the original is never rewritten.
    case foreign

    /// The first version writing the current layout of positions.
    public static let firstCurrent = (major: 0, minor: 15)

    public init(sourceFormatVersion: String?, isRnote: Bool) {
        guard isRnote else {
            self = .foreign
            return
        }
        // A new document has none.
        guard let version = sourceFormatVersion else {
            self = .current
            return
        }
        let parts = version.split(separator: ".").prefix(2).map { Int($0) }
        guard parts.count == 2, let major = parts[0], let minor = parts[1] else {
            // Unreadable: better ask than overwrite.
            self = .olderRnote(version: version)
            return
        }
        self = (major, minor) < Self.firstCurrent ? .olderRnote(version: version) : .current
    }
}

/// The answer to "how shall the older file be saved".
public enum SaveChoice: Equatable, Sendable {
    /// Rewrite in the current format, after keeping a copy of the original.
    case upgradeKeepingBackup
    /// Keep the file in rnote 0.14 format. Not available until the 0.14 export exists (M3).
    case keepOlderFormat
    /// Leave the original alone and save somewhere else.
    case saveCopy

    public static func options(for origin: FileOrigin) -> [SaveChoice] {
        switch origin {
        case .current: []
        // Seam for M3: add `.keepOlderFormat` here once the engine exports 0.14.
        case .olderRnote: [.upgradeKeepingBackup, .saveCopy]
        case .foreign: [.saveCopy]
        }
    }
}

/// The gate in front of the original file.
public struct SaveGate: Equatable, Sendable, Codable {
    public private(set) var origin: FileOrigin
    private var resolved = false

    public init(origin: FileOrigin = .current) {
        self.origin = origin
    }

    /// Whether the original file must stay untouched.
    public var isLocked: Bool { origin != .current && !resolved }

    /// The user chose to upgrade, or the content now lives in a file of the current format.
    public mutating func unlock() {
        resolved = true
    }
}
