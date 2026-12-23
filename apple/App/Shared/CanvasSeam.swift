import MnoteCore
import SwiftUI

/// The only place which knows what draws the document.
/// Placeholder until `MnoteCanvas.CanvasView` (branch m1/canvas) is merged: it shows the engine's
/// thumbnail and takes no input.
struct CanvasSeam: View {
    let session: DocumentSession
    @State private var image: Image?

    var body: some View {
        ZStack {
            Rectangle().fill(.background.secondary)
            if let image {
                image.resizable().scaledToFit().padding()
            } else {
                Text("Canvas placeholder").foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("canvas")
        .accessibilityLabel("Canvas")
        .task(id: "\(session.generation) \(session.contentRevision)") {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let data = await session.engine.thumbnailPNG() else { return }
            image = Image(data: data)
        }
    }
}

extension Image {
    init?(data: Data) {
        #if os(macOS)
            guard let image = NSImage(data: data) else { return nil }
            self.init(nsImage: image)
        #else
            guard let image = UIImage(data: data) else { return nil }
            self.init(uiImage: image)
        #endif
    }
}
