// mnote — GPL-3.0-or-later.
import QuickLookUI
import UniformTypeIdentifiers
import MnoteCore
import MnoteIO

/// Data-based Quick Look preview: the document as a PDF (one page per content page).
final class PreviewProvider: QLPreviewProvider, QLPreviewingController {
    func providePreview(for request: QLFilePreviewRequest) async throws -> QLPreviewReply {
        let store = try RnoteFile.decode(Data(contentsOf: request.fileURL))
        let title = request.fileURL.deletingPathExtension().lastPathComponent
        let pdf = try Exporter.exportDocument(store, title: title)
        let format = store.document.config.format
        let reply = QLPreviewReply(dataOfContentType: .pdf, contentSize: CGSize(width: format.width, height: format.height)) { _ in pdf }
        reply.title = request.fileURL.lastPathComponent
        return reply
    }
}
