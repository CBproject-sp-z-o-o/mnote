import Foundation

/// Writes that survive a kill at any moment: either the old file or the new one, never a mix.
public enum AtomicFile {
    public static func write(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appending(path: ".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        do {
            try writeSynced(data, to: temporary)
            guard rename(temporary.path(percentEncoded: false), url.path(percentEncoded: false)) == 0
            else { throw posixError(url) }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
        sync(directory: directory)
    }

    /// Create the file (not atomically) and fsync it, for callers which rename it themselves.
    public static func writeSynced(_ data: Data, to url: URL) throws {
        let fd = open(url.path(percentEncoded: false), O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else { throw posixError(url) }
        defer { close(fd) }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let n = Foundation.write(fd, bytes.baseAddress! + offset, bytes.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw posixError(url)
                }
                offset += n
            }
        }
        guard fsync(fd) == 0 else { throw posixError(url) }
    }

    private static func sync(directory: URL) {
        let fd = open(directory.path(percentEncoded: false), O_RDONLY)
        guard fd >= 0 else { return }
        fsync(fd)
        close(fd)
    }

    private static func posixError(_ url: URL) -> any Error {
        // Cocoa error with the POSIX one underneath, so "disk full" and "read only" read well.
        let code: CocoaError.Code =
            switch errno {
            case ENOSPC, EDQUOT: .fileWriteOutOfSpace
            case EACCES, EPERM: .fileWriteNoPermission
            case EROFS: .fileWriteVolumeReadOnly
            default: .fileWriteUnknown
            }
        return CocoaError(
            code,
            userInfo: [
                NSURLErrorKey: url,
                NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(errno)),
            ])
    }
}
