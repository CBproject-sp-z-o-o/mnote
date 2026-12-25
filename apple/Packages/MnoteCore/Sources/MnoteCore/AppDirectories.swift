public import Foundation

/// Where the app keeps its own files (inside the sandbox container).
public enum AppDirectories {
    public static var support: URL {
        URL.applicationSupportDirectory.appending(path: folder, directoryHint: .isDirectory)
    }
    private static var folder: String {
        #if DEBUG
            // UI tests keep their state apart from the user's.
            if ProcessInfo.processInfo.arguments.contains("-mnoteIsolated") { return "mnote-uitests" }
        #endif
        return "mnote"
    }
    public static var drafts: URL { support.appending(path: "Drafts", directoryHint: .isDirectory) }
    /// Where backups go which cannot be made beside the original. On iOS the Files app shows it.
    public static var backups: URL {
        #if os(macOS)
            support.appending(path: "Backups", directoryHint: .isDirectory)
        #else
            URL.documentsDirectory.appending(path: "Backups", directoryHint: .isDirectory)
        #endif
    }
    /// Exchanges of files under way, see `SafeReplace`.
    public static var pending: URL { support.appending(path: "Pending", directoryHint: .isDirectory) }
    public static var defaults: URL { support.appending(path: "NewDocumentDefaults.json") }
}
