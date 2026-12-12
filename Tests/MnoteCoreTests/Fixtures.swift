import Foundation
/// Fixture .rnote files (copied from Rnote's misc/file-tests).
enum Fixtures {
    static let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures")
    static var all: [URL] { (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).filter { $0.pathExtension == "rnote" }.sorted { $0.path < $1.path }) ?? [] }
}
