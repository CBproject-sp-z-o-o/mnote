// mnote — GPL-3.0-or-later.
// mnote-cli: port of rnote-cli (test, create, import, thumbnail, export).
import ArgumentParser
import CoreGraphics
import Foundation
import MnoteCore
import MnoteIO

@main struct MnoteCLI: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mnote-cli", abstract: "mnote command line (rnote-cli parity)",
        subcommands: [TestCommand.self, CreateCommand.self, ImportCommand.self, ExportCommand.self, ThumbnailCommand.self])
}

struct CLIError: Error, CustomStringConvertible, LocalizedError {
    var description: String
    var errorDescription: String? { description }
    init(_ d: String) { description = d }
}

// MARK: Helpers

func requireRnote(_ path: String, mustExist: Bool = true) throws {
    var isDir: ObjCBool = false
    let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
    if mustExist, !exists || isDir.boolValue { throw CLIError("Expected file, found nothing or a directory: \"\(path)\"") }
    guard URL(fileURLWithPath: path).pathExtension == "rnote" else { throw CLIError("Expected file with extension \"rnote\": \"\(path)\"") }
}

func loadRnote(_ path: String) throws -> Store { try RnoteFile.decode(Data(contentsOf: URL(fileURLWithPath: path))) }

func openInDefaultApp(_ url: URL) throws {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    p.arguments = [url.path]
    try p.run()
}

extension SplitOrder: ExpressibleByArgument {}
extension DocExportFormat: ExpressibleByArgument {}
extension ExportImageFormat: ExpressibleByArgument {}
extension SelectionCollision: ExpressibleByArgument {}
extension OnConflict: ExpressibleByArgument {}

// MARK: test / create / import / thumbnail

struct TestCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "test", abstract: "Tests if the specified files can be opened and are valid rnote files.")
    @Argument var rnoteFiles: [String] = []

    func run() throws {
        print("Testing..")
        for f in rnoteFiles {
            try requireRnote(f)
            do { _ = try loadRnote(f) } catch { throw CLIError("Test failed for file \"\(f)\", Err: \(error)") }
            print("Test succeeded for file \"\(f)\"")
        }
        print("Tests finished successfully!")
    }
}

struct CreateCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "create", abstract: "Create a new (empty) rnote file.")
    @Argument var rnoteFile: String

    func run() throws {
        print("Creating new file..")
        guard URL(fileURLWithPath: rnoteFile).pathExtension == "rnote" else { throw CLIError("Expected extension \"rnote\": \"\(rnoteFile)\"") }
        try RnoteFile.encode(Store()).write(to: URL(fileURLWithPath: rnoteFile))
        print("File creation finished!")
    }
}

struct ImportCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "import",
        abstract: "Imports the specified input file and saves it as a rnote save file. Currently only .xopp files can be imported.")
    @Argument(help: "The rnote save file.") var rnoteFile: String
    @Option(name: [.customShort("i"), .long], help: "The import input file.") var inputFile: String
    @Option(help: "When importing a .xopp file, the import dpi can be specified.") var xoppDpi: Double = 96

    func run() throws {
        print("Importing..")
        try requireRnote(rnoteFile, mustExist: false)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: inputFile, isDirectory: &isDir), !isDir.boolValue else { throw CLIError("Expected file: \"\(inputFile)\"") }
        let store = try XoppImport.store(from: Data(contentsOf: URL(fileURLWithPath: inputFile)), dpi: xoppDpi)
        try RnoteFile.encode(store).write(to: URL(fileURLWithPath: rnoteFile))
        print("Import \"\(inputFile)\" to \"\(rnoteFile)\" succeeded")
        print("Import finished!")
    }
}

struct ThumbnailCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "thumbnail", abstract: "Generate a thumbnail (PNG) from a given rnote file.")
    @Argument(help: "The rnote file for which a thumbnail will be created.") var rnoteFile: String
    @Argument(help: "Output path for the thumbnail.") var output: String
    @Option(name: [.short, .long], help: "Size of the thumbnail in pixel.") var size: Int = 256
    @Option(name: [.short, .long], help: "Seconds thumbnail generation may take. 0 for unlimited; default 5.") var timeout: Int?

    func run() throws {
        print("Thumbnail...")
        let secs = timeout ?? 5
        if secs > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(secs)) { FileHandle.standardError.write(Data("Error: Timeout reached\n".utf8)); Foundation.exit(1) }
        }
        try requireRnote(rnoteFile)
        let store = try loadRnote(rnoteFile)
        guard let img = Exporter.thumbnail(of: store, maxSize: CGSize(width: size, height: size)) else { throw CLIError("Generating thumbnail failed.") }
        let data = try Exporter.encode(img, .png)
        try data.write(to: URL(fileURLWithPath: output))
    }
}
