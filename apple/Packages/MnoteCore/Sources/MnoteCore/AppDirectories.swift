public import Foundation

/// Where the app keeps its own files (inside the sandbox container).
public enum AppDirectories {
    public static var support: URL {
        URL.applicationSupportDirectory.appending(path: "mnote", directoryHint: .isDirectory)
    }
    public static var drafts: URL { support.appending(path: "Drafts", directoryHint: .isDirectory) }
    public static var backups: URL { support.appending(path: "Backups", directoryHint: .isDirectory) }
    public static var defaults: URL { support.appending(path: "NewDocumentDefaults.json") }
}
