// mnote — GPL-3.0-or-later.
import QuickLookThumbnailing
import MnoteCore
import MnoteIO

/// Quick Look / Finder thumbnails: the document's content fitted into the requested size.
final class ThumbnailProvider: QLThumbnailProvider {
    override func provideThumbnail(for request: QLFileThumbnailRequest, _ handler: @escaping (QLThumbnailReply?, (any Error)?) -> Void) {
        do {
            let store = try RnoteFile.decode(Data(contentsOf: request.fileURL))
            let max = CGSize(width: request.maximumSize.width * request.scale, height: request.maximumSize.height * request.scale)
            guard let image = Exporter.thumbnail(of: store, maxSize: max) else { throw CocoaError(.fileReadCorruptFile) }
            let size = CGSize(width: Double(image.width) / request.scale, height: Double(image.height) / request.scale)
            handler(QLThumbnailReply(contextSize: size) { ctx in
                ctx.draw(image, in: CGRect(origin: .zero, size: size))
                return true
            }, nil)
        } catch { handler(nil, error) }
    }
}
