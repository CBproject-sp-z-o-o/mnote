// mnote — GPL-3.0-or-later.
import SwiftUI

/// Adds Cmd-F find (OCR + typed text) and Spotlight donation to a document's editor view.
private struct FindSupport: ViewModifier {
    let document: MnoteDocument
    @State private var search: SearchController
    @Environment(\.documentConfiguration) private var configuration

    init(document: MnoteDocument) {
        self.document = document
        _search = State(initialValue: SearchController(document: document))
    }

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if search.isOpen { FindBar(search: search).padding(.top, 10).transition(.move(edge: .top).combined(with: .opacity)) }
            }
            .animation(.smooth(duration: 0.2), value: search.isOpen)
            .onReceive(NotificationCenter.default.publisher(for: .mnoteFind)) { n in
                if (n.object as? MnoteDocument) === document { search.open() }
            }
            .onChange(of: configuration?.fileURL, initial: true) { search.fileURL = configuration?.fileURL }
            .onAppear { search.start() }
            .onDisappear { search.close(); search.schedule(after: .zero) }
    }
}

extension View {
    func findAndSpotlight(document: MnoteDocument) -> some View { modifier(FindSupport(document: document)) }
}

private struct FindBar: View {
    let search: SearchController
    @FocusState private var focused: Bool

    var body: some View {
        @Bindable var s = search
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Find in handwriting and text", text: $s.query)
                .textFieldStyle(.plain)
                .frame(width: 220)
                .focused($focused)
                .onKeyPress(.return, phases: .down) { press in
                    search.step(press.modifiers.contains(.shift) ? -1 : 1)
                    return .handled
                }
            if search.isIndexing {
                ProgressView().controlSize(.small)
            } else if !search.query.isEmpty {
                Text(search.matches.isEmpty ? "No matches" : "\(search.current + 1) of \(search.matches.count)")
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            Button { search.step(-1) } label: { Label("Previous Match", systemImage: "chevron.up") }
                .keyboardShortcut("g", modifiers: [.command, .shift]).disabled(search.matches.isEmpty)
            Button { search.step(1) } label: { Label("Next Match", systemImage: "chevron.down") }
                .keyboardShortcut("g").disabled(search.matches.isEmpty)
            Button("Done") { search.close() }.keyboardShortcut(.cancelAction)
        }
        .buttonStyle(.plain).labelStyle(.iconOnly)
        .padding(.horizontal, 14).padding(.vertical, 8)
        .glassEffect(.regular, in: .capsule)
        .onAppear { focused = true }
        .onChange(of: search.focusToken) { focused = true }
    }
}
