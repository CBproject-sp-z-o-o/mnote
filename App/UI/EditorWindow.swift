// mnote — GPL-3.0-or-later.
import SwiftUI
import MnoteCore
import MnoteEngine

/// One document window: workspace sidebar, canvas, per-pen inspector, customisable toolbar.
struct EditorWindow: View {
    let document: MnoteDocument
    @State private var state: EditorState
    @State private var showSettings = false

    init(document: MnoteDocument) {
        self.document = document
        _state = State(initialValue: EditorState(document: document))
    }

    private var engine: Engine { document.engine }

    var body: some View {
        @Bindable var s = state
        #if os(macOS)
        NavigationSplitView(columnVisibility: $s.columns) {
            WorkspaceSidebar(state: state)
                .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 360)
        } detail: {
            canvas
        }
        .frame(minWidth: 640, minHeight: 420)
        .toolbar(id: "mnote.editor") { toolbar }
        .toolbar(state.focusMode ? .hidden : .automatic, for: .windowToolbar)
        .modifier(chrome)
        #else
        // iPadOS: the document browser replaces the workspace sidebar; the inspector becomes a sheet in compact width.
        canvas
            .toolbar(id: "mnote.editor") { toolbar }
            .modifier(chrome)
        #endif
    }

    private var canvas: some View {
        @Bindable var s = state
        return DocumentEditorView(document: document)
            .findAndSpotlight(document: document)
            .overlay(alignment: .bottom) {
                if !engine.selection.isEmpty {
                    SelectionPalette(engine: engine).padding(.bottom, 16).transition(.opacity.combined(with: .scale(0.95)))
                }
            }
            .animation(.smooth(duration: 0.2), value: engine.selection.isEmpty)
            .inspector(isPresented: $s.showInspector) {
                PenInspector(engine: engine).inspectorColumnWidth(min: 260, ideal: 290, max: 380)
            }
    }

    /// Scene values, sheets, alerts and importers shared by both platforms.
    private var chrome: some ViewModifier { EditorChrome(state: state, document: document, showSettings: $showSettings) }
}

private struct EditorChrome: ViewModifier {
    let state: EditorState
    let document: MnoteDocument
    @Binding var showSettings: Bool
    #if os(macOS)
    @Environment(\.controlActiveState) private var activeState
    #endif
    private var engine: Engine { document.engine }

    func body(content: Content) -> some View {
        @Bindable var s = state
        content
        .focusedSceneValue(\.mnoteDocument, document)
        .focusedSceneValue(\.editor, state)
        .sheet(item: $s.sheet) { EditorSheet(state: state, sheet: $0) }
        .alert("Clear the document?", isPresented: $s.confirmClear) {
            Button("Clear", role: .destructive) { state.clearDocument() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("All strokes are removed. You can undo this.") }
        .confirmationDialog("Replace the current document with the Xournal++ file?", isPresented: Binding(get: { state.pendingXopp != nil }, set: { if !$0 { state.pendingXopp = nil } })) {
            Button("Replace", role: .destructive) { state.replaceWithXopp() }
            Button("Cancel", role: .cancel) { state.pendingXopp = nil }
        } message: { Text("This cannot be undone.") }
        .alert("mnote", isPresented: Binding(get: { state.error != nil }, set: { if !$0 { state.error = nil } })) {
            Button("OK") {}
        } message: { Text(state.error ?? "") }
        .onAppear {
            if !state.configured { state.configured = true; engine.config = AppPrefs.shared.penConfig }
            ActiveEditor.state = state
        }
        #if os(macOS)
        .onChange(of: activeState) { if activeState == .key { ActiveEditor.state = state } }
        #else
        .fileImporter(isPresented: $s.showImporter, allowedContentTypes: EditorState.importTypes, allowsMultipleSelection: true) { state.importPicked($0) }
        .fileMover(isPresented: Binding(get: { state.exportedFile != nil }, set: { if !$0 { state.exportedFile = nil } }), file: state.exportedFile) { _ in }
        .sheet(isPresented: $showSettings) { NavigationStack { SettingsView().navigationTitle("Settings").navigationBarTitleDisplayMode(.inline).toolbar { Button("Done") { showSettings = false } } } }
        .onReceive(NotificationCenter.default.publisher(for: .mnoteShowInspector)) { _ in state.showInspector = true }
        #endif
    }
}

extension EditorWindow {

    @ToolbarContentBuilder private var toolbar: some CustomizableToolbarContent {
        ToolbarItem(id: "pens", placement: .principal) {
            Picker("Pen", selection: Binding(get: { engine.penStyle }, set: { engine.selectPen($0) })) {
                ForEach(PenStyle.allCases, id: \.self) { Label($0.title, systemImage: $0.symbol).tag($0) }
            }
            .pickerStyle(.segmented).labelStyle(.iconOnly)
        }
        ToolbarItem(id: "color") {
            ColorPicker("Stroke Colour", selection: Binding(get: { engine.strokeColor.color }, set: { engine.strokeColor = RGBA($0) }), supportsOpacity: true)
                .labelsHidden().help("Stroke colour")
        }
        ToolbarItem(id: "width") {
            Menu {
                ForEach(AppPrefs.shared.widthPresets[engine.penStyle.rawValue] ?? [2, 6, 14], id: \.self) { w in
                    Button("\(w, specifier: "%g") px") { engine.penWidth = w }
                }
            } label: { Label("Width", systemImage: "lineweight") }
            .disabled(!engine.hasWidth).help("Width presets")
        }
        ToolbarItem(id: "history") {
            ControlGroup {
                Button { engine.undo() } label: { Label("Undo", systemImage: "arrow.uturn.backward") }.disabled(!engine.canUndo)
                Button { engine.redo() } label: { Label("Redo", systemImage: "arrow.uturn.forward") }.disabled(!engine.canRedo)
            }
        }
        ToolbarItem(id: "zoom") {
            Menu {
                Button("Zoom In") { state.zoom(by: 1.25) }
                Button("Zoom Out") { state.zoom(by: 0.8) }
                Button("Actual Size") { state.resetZoom() }
                Button("Fit Width") { state.fitWidth() }
            } label: { Text("\(Int((engine.camera.zoom * 100).rounded()))%").monospacedDigit() }
            .help("Zoom")
        }
        ToolbarItem(id: "addPage") {
            Button { state.addPage() } label: { Label("Add Page", systemImage: "doc.badge.plus") }
                .disabled(engine.store.document.config.layout != .fixedSize).help("Add page")
        }
        ToolbarItem(id: "docSettings") { DocumentSettingsButton(document: document) }
        #if os(iOS)
        ToolbarItem(id: "more", placement: .primaryAction) {
            Menu {
                Button { state.importFiles() } label: { Label("Import…", systemImage: "square.and.arrow.down") }
                Button { state.sheet = .exportDocument } label: { Label("Export Document…", systemImage: "square.and.arrow.up") }
                Button { state.sheet = .exportSelection } label: { Label("Export Selection…", systemImage: "square.and.arrow.up.on.square") }
                    .disabled(engine.selection.isEmpty)
                Divider()
                Button { NotificationCenter.default.post(name: .mnoteFind, object: document) } label: { Label("Find…", systemImage: "magnifyingglass") }
                Button(role: .destructive) { state.confirmClear = true } label: { Label("Clear Document…", systemImage: "trash") }
                Divider()
                Button { showSettings = true } label: { Label("Settings", systemImage: "gearshape") }
            } label: { Label("More", systemImage: "ellipsis.circle") }
        }
        #endif
        ToolbarItem(id: "inspector", placement: .primaryAction) {
            Button { state.showInspector.toggle() } label: { Label("Inspector", systemImage: "sidebar.trailing") }.help("Show or hide the inspector")
        }
    }
}

private struct DocumentSettingsButton: View {
    let document: MnoteDocument
    var engine: Engine { document.engine }
    @State private var shown = false
    @State private var draft = DocDefaults()

    var body: some View {
        Button {
            draft = DocDefaults(engine.store.document.config)
            shown = true
        } label: { Label("Document Settings", systemImage: "doc.badge.gearshape") }
        .help("Document settings")
        .popover(isPresented: $shown) {
            DocumentSettingsForm(config: Binding(get: { draft }, set: { new in draft = new; document.editDocument { new.apply(to: $0) } }))
                .frame(width: 380, height: 520)
        }
    }
}

/// Floating actions for the current selection.
private struct SelectionPalette: View {
    let engine: Engine

    var body: some View {
        HStack(spacing: 14) {
            Button { engine.duplicateSelection() } label: { Label("Duplicate", systemImage: "plus.square.on.square") }.help("Duplicate")
            ColorPicker("Recolour", selection: Binding(get: { engine.strokeColor.color }, set: { engine.setSelectionStrokeColor(RGBA($0)) }), supportsOpacity: true)
                .labelsHidden().help("Recolour")
            Button { engine.invertSelectionBrightness() } label: { Label("Invert Brightness", systemImage: "circle.lefthalf.filled") }.help("Invert brightness")
            Toggle(isOn: engine.bind(\.selector.resizeLockAspectRatio)) { Label("Lock Aspect Ratio", systemImage: "lock.rectangle") }
                .toggleStyle(.button).help("Lock aspect ratio")
            Button(role: .destructive) { engine.trashSelection() } label: { Label("Delete", systemImage: "trash") }.help("Delete")
        }
        .buttonStyle(.plain).labelStyle(.iconOnly)
        .padding(.horizontal, 18).padding(.vertical, 10)
        .glassEffect(.regular, in: .capsule)
    }
}
