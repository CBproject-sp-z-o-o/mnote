import Darwin
public import Foundation

/// Replaces a document file without ever destroying content which is not the expected one.
///
/// Other writers, sync clients above all, put files in place by rename and ask nobody. A check
/// before the replacement cannot see one which lands in between, so the two files are exchanged
/// in one step and what came out is looked at afterwards.
public enum SafeReplace {
    public enum Outcome: Equatable, Sendable {
        case replaced
        /// The file is someone else's version. It is in place, and `data` was not written.
        case changedByOthers
        /// The file is gone.
        case deleted
        /// The file is there and cannot be read, so it is left alone.
        case unreadable
        /// Another writer's version could not stay in the file and is at this place.
        indirect case keptAside(URL, then: Outcome)
    }

    public struct Leftover: Sendable {
        public let copy: URL
        public let target: URL
    }

    public static func leftovers(rescue: URL) -> [Leftover] { [] }

    private enum Content {
        case missing, unreadable
        case found(String)
    }

    private static func content(_ url: URL) -> Content {
        do {
            return .found(contentHash(try Data(contentsOf: url)))
        } catch CocoaError.fileReadNoSuchFile {
            return .missing
        } catch {
            return .unreadable
        }
    }

    /// - Parameters:
    ///   - base: the hash of the content which may be replaced, nil if there is to be no file yet.
    ///   - rescue: where a version goes which has no other place, if three writers meet.
    ///   - swap: whether the volume can exchange two files; asked if nil. Without that, a writer
    ///     landing between the last check and the rename is overwritten.
    ///   - meanwhile: for tests, another writer between the check and the replacement.
    public static func replace(
        _ target: URL, with data: Data, base: String?, rescue: URL, swap: Bool? = nil,
        meanwhile: (() -> Void)? = nil, beforeSwapBack: (() throws -> Void)? = nil
    ) throws -> Outcome {
        switch content(target) {
        case .unreadable: return .unreadable
        case .missing where base != nil: return .deleted
        case .found(let hash) where hash != base: return .changedByOthers
        case .missing, .found: break
        }
        let manager = FileManager.default
        // The only place a sandboxed app may prepare a replacement for a file it was given.
        let folder = try manager.url(
            for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: target,
            create: true)
        var disposable = true
        defer { if disposable { try? manager.removeItem(at: folder) } }
        let new = folder.appending(path: target.lastPathComponent)
        try AtomicFile.writeSynced(data, to: new)
        let from = new.path(percentEncoded: false)
        let to = target.path(percentEncoded: false)

        guard base != nil else {
            meanwhile?()
            if renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 { return .replaced }
            if errno == EEXIST { return .changedByOthers }
            throw posix()
        }
        copyMetadata(of: target, to: new)
        meanwhile?()
        let swaps =
            swap
            ?? ((try? target.resourceValues(forKeys: [.volumeSupportsSwapRenamingKey])
                .volumeSupportsSwapRenaming) ?? false)
        guard swaps else {
            guard case .found(let hash) = content(target), hash == base else {
                return .changedByOthers
            }
            guard rename(from, to) == 0 else { throw posix() }
            return .replaced
        }
        guard renamex_np(from, to, UInt32(RENAME_SWAP)) == 0 else {
            if errno == ENOENT { return .deleted }
            throw posix()
        }
        // `new` now holds what was in the file.
        let out = content(new)
        if case .found(let hash) = out, hash == base { return .replaced }
        // Someone else's: put it back.
        disposable = false
        try beforeSwapBack?()
        guard renamex_np(from, to, UInt32(RENAME_SWAP)) == 0 else {
            // The file was removed now; theirs still has to survive.
            try keep(new, in: rescue)
            disposable = true
            return .deleted
        }
        if case .found(let hash) = content(new), hash == contentHash(data) {
            disposable = true
        } else if renamex_np(from, to, UInt32(RENAME_SWAP)) == 0 {
            // A third writer landed: the newest stays in the file, the one before is kept.
            try keep(new, in: rescue)
            disposable = true
        }
        if case .unreadable = out { return .unreadable }
        return .changedByOthers
    }

    private static func keep(_ file: URL, in folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = file.deletingPathExtension().lastPathComponent
        try FileManager.default.moveItem(
            at: file,
            to: URL.free(in: folder, named: "\(name) (other version)", extension: file.pathExtension))
    }

    /// Permissions, access lists, extended attributes with the tags, and the creation date.
    private static func copyMetadata(of old: URL, to new: URL) {
        let from = old.path(percentEncoded: false)
        let to = new.path(percentEncoded: false)
        for part in [COPYFILE_XATTR, COPYFILE_ACL, COPYFILE_STAT] {
            copyfile(from, to, nil, copyfile_flags_t(part))
        }
        var new = new
        var values = URLResourceValues()
        values.creationDate = try? old.resourceValues(forKeys: [.creationDateKey]).creationDate
        values.contentModificationDate = .now
        try? new.setResourceValues(values)
    }

    private static func posix() -> any Error {
        let code: CocoaError.Code =
            switch errno {
            case ENOSPC, EDQUOT: .fileWriteOutOfSpace
            case EACCES, EPERM: .fileWriteNoPermission
            case EROFS: .fileWriteVolumeReadOnly
            default: .fileWriteUnknown
            }
        return CocoaError(
            code,
            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(errno))])
    }
}
