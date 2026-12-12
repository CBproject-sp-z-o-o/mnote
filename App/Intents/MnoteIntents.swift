// mnote — GPL-3.0-or-later.
import AppIntents
import UniformTypeIdentifiers
import MnoteCore
import MnoteIO

enum ExportKind: String, AppEnum {
    case pdf, png
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Format"
    static let caseDisplayRepresentations: [ExportKind: DisplayRepresentation] = [.pdf: "PDF", .png: "PNG"]
}

/// Shortcuts action: .rnote file in, PDF (all content pages) or PNG (first content page) file out.
struct ExportDocumentIntent: AppIntent {
    static let title: LocalizedStringResource = "Export mnote Document"
    static let description = IntentDescription("Exports an mnote document as a PDF or PNG file.", categoryName: "Documents")

    @Parameter(title: "Document") var document: IntentFile
    @Parameter(title: "Format", default: .pdf) var format: ExportKind

    static var parameterSummary: some ParameterSummary { Summary("Export \(\.$document) as \(\.$format)") }

    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> {
        let store = try RnoteFile.decode(document.data)
        let stem = ((document.filename as NSString).deletingPathExtension as String).nonEmpty ?? "mnote"
        switch format {
        case .pdf:
            return .result(value: IntentFile(data: try Exporter.exportDocument(store, title: stem), filename: "\(stem).pdf", type: .pdf))
        case .png:
            var prefs = DocPagesExportPrefs()
            prefs.format = .png
            guard let page = try Exporter.exportPages(store, prefs: prefs).first else { throw IntentError.empty }
            return .result(value: IntentFile(data: page, filename: "\(stem).png", type: .png))
        }
    }
}

/// Shortcuts action: a blank document file with the default page format.
struct NewDocumentIntent: AppIntent {
    static let title: LocalizedStringResource = "New mnote Document"
    static let description = IntentDescription("Creates an empty mnote document.", categoryName: "Documents")

    @Parameter(title: "Name", default: "Untitled") var name: String

    static var parameterSummary: some ParameterSummary { Summary("Create an mnote document named \(\.$name)") }

    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> {
        .result(value: IntentFile(data: try RnoteFile.encode(Store()), filename: "\(name.nonEmpty ?? "Untitled").rnote", type: .rnote))
    }
}

enum IntentError: Error, CustomLocalizedStringResourceConvertible {
    case empty
    var localizedStringResource: LocalizedStringResource { "The document has no content to export." }
}

struct MnoteShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: NewDocumentIntent(), phrases: ["Create a new \(.applicationName) document"], shortTitle: "New Document", systemImageName: "doc.badge.plus")
        AppShortcut(intent: ExportDocumentIntent(), phrases: ["Export an \(.applicationName) document"], shortTitle: "Export Document", systemImageName: "square.and.arrow.up")
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
