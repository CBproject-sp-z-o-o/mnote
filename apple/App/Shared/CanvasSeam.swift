import MnoteCanvas
import MnoteCore
import MnoteEngine
import SwiftUI

/// The only place which knows what draws the document.
struct CanvasSeam: View {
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
            self.controller = controller
            controller.frameReady()
        } catch {
            session.errorMessage = error.localizedDescription
        }
    }
}
