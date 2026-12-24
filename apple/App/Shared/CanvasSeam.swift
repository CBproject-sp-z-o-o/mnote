import MnoteCanvas
import MnoteCore
import MnoteEngine
import SwiftUI

/// The only place which knows what draws the document.
struct CanvasSeam: View {
    #if DEBUG
        /// Canvases built in this process, for scripted tests.
        static var built = 0
    #endif
    let session: DocumentSession
    @State private var controller: CanvasController?

    var body: some View {
        ZStack {
            if let controller {
                CanvasView(controller: controller)
                    // A new engine needs a new view.
                    .id(ObjectIdentifier(controller))
            }
        }
        .accessibilityElement()
        .accessibilityIdentifier("canvas")
        .accessibilityLabel("Canvas")
        .onAppear { attach() }
        .onChange(of: session.generation) { attach() }
    }

    private func attach() {
        guard let engine = session.engine as? EngineDocument else { return }
        do {
            let controller = try CanvasController(source: engine)
            controller.onShortcut = { [weak engine] key in _ = engine?.handle.shortcut(key: key) }
            session.onFrameReady = { [weak controller] in controller?.frameReady() }
            #if DEBUG
                Self.built += 1
            #endif
            self.controller = controller
            controller.frameReady()
        } catch {
            session.errorMessage = error.localizedDescription
        }
    }
}
