public import Foundation

extension URL {
    /// "Untitled.rnote", "Untitled 2.rnote" and so on: the first name not taken.
    public static func free(
        in folder: URL, named base: String, extension ext: String = "rnote"
    ) -> URL {
        var url = folder.appending(path: "\(base).\(ext)")
        var n = 2
        while FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
            url = folder.appending(path: "\(base) \(n).\(ext)")
            n += 1
        }
        return url
    }
}
