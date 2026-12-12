// mnote — GPL-3.0-or-later.
// `export doc | doc-pages | selection (all | rect x y w h)`.
// Unlike clap's global arguments, the shared options are accepted after the leaf subcommand name:
//   mnote-cli export doc -f pdf --no-background a.rnote
import ArgumentParser
import Foundation
import MnoteCore
import MnoteIO

struct ExportCommon: ParsableArguments {
    @Option(help: "Action when an output file already exists: ask, overwrite, skip or suffix.") var onConflict: OnConflict = .ask
    @Flag(name: [.customShort("b"), .long], help: "Export without background.") var noBackground = false
    @Flag(name: [.customShort("p"), .long], help: "Export without background pattern.") var noPattern = false
    @Flag(help: "Optimize the background and stroke colors for printing.") var optimizePrinting = false
    @Flag(help: "Inspect the result after the export is finished (opens the output folder for doc-pages).") var open = false

    /// Interactive prompt for `--on-conflict ask`; nil when stdin is not a terminal.
    var resolver: ConflictResolver {
        ConflictResolver(policy: onConflict, prompt: isatty(STDIN_FILENO) == 0 ? nil : { url in
            while true {
                print("File \"\(url.path)\" already exists: [o]verwrite, [s]kip, s[u]ffix, [O]verwrite all, [S]kip all, s[U]ffix all, [v]iew: ", terminator: "")
                guard let line = readLine(), let c = line.first else { return nil }
                switch c {
                case "o": return (.overwrite, false)
                case "O": return (.overwrite, true)
                case "s": return (.skip, false)
                case "S": return (.skip, true)
                case "u": return (.suffix, false)
                case "U": return (.suffix, true)
                case "v": try? openInDefaultApp(url)
                default: continue
                }
            }
        })
    }

    func checkFiles(_ rnoteFiles: [String]) throws {
        guard !rnoteFiles.isEmpty else { throw CLIError("There must be at least one rnote file specified for exporting.") }
        for f in rnoteFiles { try requireRnote(f) }
    }
}

struct FileArgs<T: ExpressibleByArgument>: ParsableArguments {
    @Option(name: [.customShort("o"), .long], help: "The export output file. Exclusive with --output-format.") var outputFile: String?
    @Option(name: [.customShort("f"), .long], help: "The export output format. Exclusive with --output-file.") var outputFormat: T?

    /// Format from `--output-format` or the extension of `--output-file`.
    func format(fromExtension parse: (String) -> T?) throws -> T {
        switch (outputFile, outputFormat) {
        case (.some(let f), nil):
            guard let t = parse(URL(fileURLWithPath: f).pathExtension) else {
                throw CLIError("The output file \"\(f)\" needs to have a supported extension to determine its file type.")
            }
            return t
        case (nil, .some(let t)): return t
        case (.some, .some): throw CLIError("\"--output-file\" and \"--output-format\" are mutually exclusive.")
        case (nil, nil): throw CLIError("Either \"--output-file\" or \"--output-format\" is required.")
        }
    }
}

struct ExportCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "export", abstract: "Exports the rnote file(s) and saves it/them in the desired format.",
        subcommands: [DocCommand.self, DocPagesCommand.self, SelectionCommand.self])

    /// Shared flow of `doc` and `selection`: one output file per input file.
    static func exportEach(_ common: ExportCommon, files: [String], outputFile: String?, ext: String, produce: (Store, URL) throws -> Data) throws {
        try common.checkFiles(files)
        if outputFile != nil, files.count > 1 {
            throw CLIError("Expected only a single rnote file. The option \"--output-format\" must be used when exporting multiple files.")
        }
        var resolver = common.resolver
        print("Exporting..")
        for f in files {
            let wanted = outputFile.map { URL(fileURLWithPath: $0) } ?? URL(fileURLWithPath: f).deletingPathExtension().appendingPathExtension(ext)
            guard let out = try resolver.resolve(wanted) else { print("Skipped \"\(wanted.path)\""); continue }
            try produce(try loadRnote(f), out).write(to: out)
            print("Export \"\(f)\" to: \"\(out.path)\" succeeded.")
            if common.open { try openInDefaultApp(out) }
        }
        print("Export finished!")
    }
}

struct DocCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "doc", abstract: "Export the entire document (format from --output-file extension or --output-format).")
    @OptionGroup var common: ExportCommon
    @OptionGroup var file: FileArgs<DocExportFormat>
    @Option(help: "Page order for layouts expanding in both directions (row-major, column-major).") var pageOrder: SplitOrder = .rowMajor
    @Argument(help: "The rnote file(s).") var rnoteFiles: [String] = []

    func run() throws {
        var prefs = DocExportPrefs()
        prefs.format = try file.format { DocExportFormat(rawValue: $0) }
        (prefs.withBackground, prefs.withPattern, prefs.optimizePrinting, prefs.pageOrder) = (!common.noBackground, !common.noPattern, common.optimizePrinting, pageOrder)
        try ExportCommand.exportEach(common, files: rnoteFiles, outputFile: file.outputFile, ext: prefs.format.fileExtension) { store, out in
            try Exporter.exportDocument(store, title: out.lastPathComponent, prefs: prefs)
        }
    }
}

struct DocPagesCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "doc-pages", abstract: "Export each page of the document(s) individually.")
    @OptionGroup var common: ExportCommon
    @Option(name: [.customShort("o"), .long], help: "The directory the pages get exported to.") var outputDir: String
    @Option(name: [.customShort("s"), .long], help: "The file name stem of the exported pages.") var outputFileStem: String?
    @Option(name: [.customShort("f"), .long], help: "The export format: svg, png or jpeg.") var exportFormat: ExportImageFormat
    @Option(help: "Page order for layouts expanding in both directions.") var pageOrder: SplitOrder = .rowMajor
    @Option(help: "Bitmap scale factor relative to the document size.") var bitmapScalefactor: Double = DocPagesExportPrefs().bitmapScaleFactor
    @Option(help: "Quality of generated Jpeg images.") var jpegQuality: Int = DocPagesExportPrefs().jpegQuality
    @Argument(help: "The rnote file(s).") var rnoteFiles: [String] = []

    func run() throws {
        try common.checkFiles(rnoteFiles)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: outputDir, isDirectory: &isDir), isDir.boolValue else { throw CLIError("Expected directory: \"\(outputDir)\"") }
        if rnoteFiles.count > 1, outputFileStem != nil { throw CLIError("The option \"--output-file-stem\" cannot be used when exporting multiple rnote files.") }
        var prefs = DocPagesExportPrefs()
        prefs.format = exportFormat
        (prefs.withBackground, prefs.withPattern, prefs.optimizePrinting, prefs.pageOrder) = (!common.noBackground, !common.noPattern, common.optimizePrinting, pageOrder)
        (prefs.bitmapScaleFactor, prefs.jpegQuality) = (bitmapScalefactor, jpegQuality)
        var resolver = common.resolver
        print("Exporting..")
        for f in rnoteFiles {
            let stem = outputFileStem ?? URL(fileURLWithPath: f).deletingPathExtension().lastPathComponent
            let pages = try Exporter.exportPages(try loadRnote(f), prefs: prefs)
            for (i, data) in pages.enumerated() {
                let name = Exporter.pageFileName(stem: stem, index: i, count: pages.count, format: exportFormat)
                let wanted = URL(fileURLWithPath: outputDir).appendingPathComponent(name)
                guard let out = try resolver.resolve(wanted) else { print("Skipped \"\(wanted.path)\""); continue }
                try data.write(to: out)
            }
            print("Export \"\(f)\" succeeded.")
        }
        if common.open { try openInDefaultApp(URL(fileURLWithPath: outputDir)) }
        print("Export finished!")
    }
}

/// Options shared by `selection all` and `selection rect`.
struct SelectionOptions: ParsableArguments {
    @OptionGroup var common: ExportCommon
    @OptionGroup var file: FileArgs<SelectionExportFormat>
    @Option(name: [.customShort("c"), .long], help: "Select strokes that are contained in or intersect the rectangle (ignored for `all`).") var selectionCollision: SelectionCollision = .contains
    @Option(help: "Bitmap scale factor relative to the document size.") var bitmapScalefactor: Double = SelectionExportPrefs().bitmapScaleFactor
    @Option(help: "Quality of generated Jpeg images.") var jpegQuality: Int = SelectionExportPrefs().jpegQuality
    @Option(help: "The margin around the exported content.") var margin: Double = SelectionExportPrefs().margin

    func export(files: [String], rect: CGRect?) throws {
        var prefs = SelectionExportPrefs()
        prefs.format = try file.format { $0 == "jpg" ? .jpeg : SelectionExportFormat(rawValue: $0) }
        (prefs.withBackground, prefs.withPattern, prefs.optimizePrinting) = (!common.noBackground, !common.noPattern, common.optimizePrinting)
        (prefs.bitmapScaleFactor, prefs.jpegQuality, prefs.margin) = (bitmapScalefactor, jpegQuality, margin)
        try ExportCommand.exportEach(common, files: files, outputFile: file.outputFile, ext: prefs.format.fileExtension) { store, _ in
            let keys = rect.map { Exporter.keys(in: store, rect: $0, collision: selectionCollision) } ?? store.drawOrder
            guard let data = try Exporter.exportSelection(store, keys: keys, prefs: prefs) else { throw CLIError("Exporting selection failed, no strokes selected.") }
            return data
        }
    }
}

struct SelectionCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "selection", abstract: "Export a selection in a document: `all` strokes or a `rect` x y width height.",
        subcommands: [All.self, Rect.self])

    struct All: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "all", abstract: "Export all strokes.", aliases: ["a"])
        @OptionGroup var options: SelectionOptions
        @Argument(help: "The rnote file(s).") var rnoteFiles: [String] = []
        func run() throws { try options.export(files: rnoteFiles, rect: nil) }
    }

    struct Rect: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "rect", abstract: "Export a rectangular area of the document.", aliases: ["r"])
        @OptionGroup var options: SelectionOptions
        @Argument(help: "X-position of the upper-left point.") var x: Double
        @Argument(help: "Y-position of the upper-left point.") var y: Double
        @Argument(help: "Width of the rectangle.") var width: Double
        @Argument(help: "Height of the rectangle.") var height: Double
        @Argument(help: "The rnote file(s).") var rnoteFiles: [String] = []
        func run() throws { try options.export(files: rnoteFiles, rect: CGRect(x: x, y: y, width: width, height: height)) }
    }
}
