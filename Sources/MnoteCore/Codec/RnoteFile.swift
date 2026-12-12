// mnote — GPL-3.0-or-later.
import Foundation

public enum RnoteFileError: Error, Sendable { case notGzip, unsupportedVersion(String), malformed(String) }

/// .rnote = gzip(JSON {"version": "...", "data": {"engine_snapshot": {...}}}). FROZEN SIGNATURES (WP1 implements).
public enum RnoteFile {
    public static let currentVersion = "0.15.0"
    /// Decodes any supported version (upgrading older layouts).
    public static func decode(_ data: Data) throws -> Store {
        try RnoteDecode.store(from: Gzip.decompress(data))
    }
    /// Always writes version 0.15.0, numbers rounded to 3 decimals, gzip-compressed.
    public static func encode(_ store: Store) throws -> Data {
        try Gzip.compress(JSONWriter.data(RnoteEncode.json(store)))
    }
}
