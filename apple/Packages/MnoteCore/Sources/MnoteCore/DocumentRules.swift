import CryptoKit
public import Foundation
import Synchronization

// The one place which decides what may happen to a document's file and drafts. Both shells ask
// here and only carry out the answer.
//
// Invariant: ink the user has drawn is never destroyed, on disk or in drafts, unless the user
// chose that (Reload, Revert, Delete, Discard). When in doubt, both versions are kept.

/// Identifies file content.
public func contentHash(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

public enum DocumentStatus: Equatable, Sendable {
    /// The file has everything.
    case clean
    /// There is ink the file does not have.
    case dirty
    /// The file was written by someone else while we had ink of our own.
    case conflict
    /// The file was deleted: what is in memory may be the only copy.
    case deleted
    /// An older file: not written before the user chose how.
    case olderLocked(dirty: Bool)
    /// Being loaded, or reopened after an engine crash.
    case recovering
}

/// What "Save" means.
public enum SaveStep: Equatable, Sendable {
    case nothing, write, askOlderFile, askConflict, askWhere, askDeleted
}
/// What closing needs first.
public enum CloseStep: Equatable, Sendable {
    case close, writeThenClose, askOlderFile, askConflict, askUntitled, askDeleted
}
/// What to do about content on disk.
public enum ChangeStep: Equatable, Sendable { case ignore, reload, conflict }

extension DocumentStatus {
    public func saveStep(hasFile: Bool) -> SaveStep {
        switch self {
        case .conflict: .askConflict
        case .deleted: .askDeleted
        case .olderLocked(let dirty): dirty ? .askOlderFile : .nothing
        case .recovering: .nothing
        case .clean: hasFile ? .nothing : .askWhere
        case .dirty: hasFile ? .write : .askWhere
        }
    }

    public func closeStep(hasFile: Bool) -> CloseStep {
        switch self {
        case .conflict: .askConflict
        case .deleted: .askDeleted
        case .olderLocked(let dirty): dirty ? .askOlderFile : .close
        // The draft stays: nothing is lost by closing now.
        case .recovering, .clean: .close
        case .dirty: hasFile ? .writeThenClose : .askUntitled
        }
    }

    /// Nothing of our own yet, so a draft can go in.
    public var isUnchanged: Bool { self == .clean || self == .olderLocked(dirty: false) }

    /// Whether autosave may write the file.
    public var mayAutosave: Bool { self == .dirty }

    /// - Parameter kept: ink was set aside because another application asked to write.
    public func changeStep(disk: String, base: String?, kept: Bool) -> ChangeStep {
        guard let base, disk != base else { return .ignore }
        return switch self {
        case .clean, .olderLocked(dirty: false): kept ? .conflict : .reload
        // A file back in the place of a deleted one is someone else's.
        case .dirty, .olderLocked(dirty: true), .conflict, .deleted: .conflict
        case .recovering: .ignore
        }
    }
}

/// Asked by the writing threads right before the file is replaced.
public final class WriteGuard: Sendable {
    private struct State {
        var base: String?
        var blocked = false
    }
    private let state = Mutex(State())

    public init() {}

    /// The content of the file as we know it.
    public var base: String? {
        get { state.withLock { $0.base } }
        set { state.withLock { $0.base = newValue } }
    }

    /// Older file or unresolved conflict.
    public var blocked: Bool {
        get { state.withLock { $0.blocked } }
        set { state.withLock { $0.blocked = newValue } }
    }

    public enum Refusal: Equatable, Sendable { case blocked, changedByOthers }

    /// - Parameter disk: what the file holds now, nil if there is none.
    public func refusal(overwriting disk: Data?) -> Refusal? {
        let (base, blocked) = state.withLock { ($0.base, $0.blocked) }
        if blocked { return .blocked }
        if let disk, let base, contentHash(disk) != base { return .changedByOthers }
        return nil
    }
}

/// What to do with a draft left behind.
public enum RecoveryStep: Equatable, Sendable {
    /// The file has exactly this content.
    case redundant
    /// The file is still the one the draft was made from.
    case intoOriginal
    /// Untitled, or the file is gone or was changed since: open beside it.
    case asCopy

    public init(draft: Draft, disk: Data?) {
        guard let disk, draft.info.filePath != nil else {
            self = .asCopy
            return
        }
        let hash = contentHash(disk)
        if hash == contentHash(draft.data) {
            self = .redundant
        } else if hash == draft.info.baseHash {
            self = .intoOriginal
        } else {
            self = .asCopy
        }
    }
}
