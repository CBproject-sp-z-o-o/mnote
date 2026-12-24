public import Foundation

/// The copy of an older file kept before it is rewritten.
public enum Backup {
    /// Next to the original as `name (rnote 0.14.2 backup).rnote`, or in `fallback` when the
    /// sandbox does not allow creating files there. Never overwrites an earlier backup.
    public static func keep(original: URL, version: String, fallback: URL) throws -> URL {
        let data = try Data(contentsOf: original)
        let base = original.deletingPathExtension().lastPathComponent
        let ext = original.pathExtension
        var lastError: (any Error)?
        for directory in [original.deletingLastPathComponent(), fallback] {
            for n in 1...100 {
                let suffix = n == 1 ? "" : " \(n)"
                let url = directory.appending(
                    path: "\(base) (rnote \(version) backup\(suffix)).\(ext)")
                if FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
                    if (try? Data(contentsOf: url)) == data { return url }
                    continue
                }
                do {
                    try AtomicFile.write(data, to: url)
                    // Read back before anyone touches the original.
                    guard try Data(contentsOf: url) == data else {
                        throw CocoaError(.fileWriteUnknown)
                    }
                    return url
                } catch {
                    lastError = error
                    break
                }
            }
        }
        throw lastError ?? CocoaError(.fileWriteUnknown)
    }
}
