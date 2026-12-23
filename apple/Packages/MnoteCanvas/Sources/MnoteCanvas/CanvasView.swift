public import SwiftUI

/// The canvas of one document.
public struct CanvasView {
    public let controller: CanvasController

    public init(controller: CanvasController) {
        self.controller = controller
    }
}

#if os(macOS)
    extension CanvasView: NSViewRepresentable {
        public func makeNSView(context: Context) -> NSView { MacCanvas(controller: controller) }
        public func updateNSView(_ view: NSView, context: Context) {
            (view as? MacCanvas)?.attach(controller)
        }
        public static func dismantleNSView(_ view: NSView, coordinator: ()) {
            (view as? MacCanvas)?.detach()
        }
    }
#else
    extension CanvasView: UIViewRepresentable {
        public func makeUIView(context: Context) -> UIView { TouchCanvas(controller: controller) }
        public func updateUIView(_ view: UIView, context: Context) {
            (view as? TouchCanvas)?.attach(controller)
        }
        public static func dismantleUIView(_ view: UIView, coordinator: ()) {
            (view as? TouchCanvas)?.detach()
        }
    }
#endif
