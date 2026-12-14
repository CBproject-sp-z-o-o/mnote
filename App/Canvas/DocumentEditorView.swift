// mnote — GPL-3.0-or-later.
import SwiftUI
import MnoteEngine

/// FROZEN SEAM: the drawing surface for one document (WP6 implements; WP7 embeds it in the window chrome).
struct DocumentEditorView: View {
    let document: MnoteDocument
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        CanvasRepresentable(engine: document.engine, undoManager: undoManager)
            .onAppear { document.undoManager = undoManager }
            .onChange(of: undoManager) { document.undoManager = undoManager }
            .task { await DebugInject.runIfRequested(document.engine) }
    }
}

#if os(macOS)
struct CanvasRepresentable: NSViewRepresentable {
    let engine: Engine
    let undoManager: UndoManager?

    func makeNSView(context: Context) -> CanvasView {
        let v = CanvasView(engine: engine)
        v.externalUndoManager = undoManager
        return v
    }

    func updateNSView(_ v: CanvasView, context: Context) {
        v.externalUndoManager = undoManager
    }
}
#else
struct CanvasRepresentable: UIViewRepresentable {
    let engine: Engine
    let undoManager: UndoManager?

    func makeUIView(context: Context) -> CanvasView {
        let v = CanvasView(engine: engine)
        v.externalUndoManager = undoManager
        return v
    }

    func updateUIView(_ v: CanvasView, context: Context) {
        v.externalUndoManager = undoManager
    }
}
#endif
