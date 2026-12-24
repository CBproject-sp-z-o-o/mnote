import MnoteCore
import MnoteEngine
import SwiftUI

/// Temporary editor: canvas, undo/redo and the pen choice. The interface is the next milestone.
struct EditorView: View {
    @Bindable var session: DocumentSession

    private static let pens: [(PenStyle, String, String)] = [
        (.brush, "Brush", "paintbrush.pointed"), (.shaper, "Shaper", "square.on.circle"),
        (.typewriter, "Typewriter", "character.cursor.ibeam"), (.eraser, "Eraser", "eraser"),
        (.selector, "Selector", "lasso"), (.tools, "Tools", "wrench.and.screwdriver"),
    ]

    // On iOS the top bar belongs to the document (name, back, rename).
    #if os(iOS)
        private static let toolPlacement = ToolbarItemPlacement.bottomBar
    #else
        private static let toolPlacement = ToolbarItemPlacement.primaryAction
    #endif

    var body: some View {
        CanvasSeam(session: session)
            .ignoresSafeArea(edges: .bottom)
            .toolbar {
                ToolbarItemGroup(placement: Self.toolPlacement) {
                    Button("Undo", systemImage: "arrow.uturn.backward") { session.undo() }
                        .disabled(!(session.state?.canUndo ?? false))
                    Button("Redo", systemImage: "arrow.uturn.forward") { session.redo() }
                        .disabled(!(session.state?.canRedo ?? false))
                    Menu {
                        Picker("Pen", selection: pen) {
                            ForEach(Self.pens, id: \.0) { style, name, symbol in
                                Label(name, systemImage: symbol).tag(style)
                            }
                        }
                        .pickerStyle(.inline)
                    } label: {
                        Label("Pen", systemImage: symbol)
                    }
                    Menu("Document", systemImage: "doc.badge.gearshape") {
                        Button("Use as Default for New Documents") {
                            Task { await session.useAsDefault() }
                        }
                        Button("Reset Default Settings") { DefaultsStore.shared.reset() }
                        #if os(iOS)
                            Button("New Document Settings…") { showsSettings = true }
                        #endif
                    }
                    #if DEBUG
                        if Testing.isActive {
                            Button("Test Stroke") { Testing.drawStrokes(1, in: session) }
                        }
                    #endif
                }
            }
            .overlay(alignment: .bottom) { notice }
            #if DEBUG
                .overlay(alignment: .topLeading) {
                    if Testing.isActive { TestStatusView(session: session) }
                }
            #endif
            #if os(iOS)
                .sheet(isPresented: $showsSettings) {
                    NavigationStack {
                        NewDocumentSettingsView()
                            .navigationTitle("New Documents")
                            .toolbar { Button("Done") { showsSettings = false } }
                    }
                }
            #endif
    }

    #if os(iOS)
        @State private var showsSettings = false
    #endif

    private var symbol: String {
        Self.pens.first { $0.0 == session.penStyle }?.2 ?? "pencil"
    }

    private var pen: Binding<PenStyle> {
        Binding(get: { session.penStyle }, set: { session.setPenStyle($0) })
    }

    @ViewBuilder private var notice: some View {
        if let message = session.errorMessage {
            HStack {
                Text(message)
                if let file = session.noticeFile {
                    #if os(macOS)
                        Button("Show in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([file])
                        }
                    #else
                        ShareLink("Share Backup", item: file)
                    #endif
                }
                Button("OK") { session.errorMessage = nil }
            }
            .padding()
            .glassEffect()
            .padding()
        }
    }
}
