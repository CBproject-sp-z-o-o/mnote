// mnote — GPL-3.0-or-later.
import SwiftUI
import UniformTypeIdentifiers
import MnoteCore
import MnoteEngine

/// A Rnote workspace: a named, coloured shortcut to a folder.
struct Workspace: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var symbol = "folder"
    var color = RGBA(r: 0.11, g: 0.44, b: 0.89)
    var path: String
    var url: URL { URL(filePath: path, directoryHint: .isDirectory) }
}

@MainActor @Observable
final class WorkspaceStore {
    static let shared = WorkspaceStore()
    static let symbols = ["folder", "book", "graduationcap", "briefcase", "house", "star", "heart", "bookmark", "tray.full",
                          "pencil.and.outline", "music.note", "flask", "globe", "leaf", "cart", "gamecontroller"]

    var workspaces: [Workspace] { didSet { UserDefaults.standard.set(try? JSONEncoder().encode(workspaces), forKey: "workspaces") } }
    var selectedID: UUID? { didSet { UserDefaults.standard.set(selectedID?.uuidString, forKey: "selectedWorkspace") } }

    private init() {
        workspaces = UserDefaults.standard.data(forKey: "workspaces").flatMap { try? JSONDecoder().decode([Workspace].self, from: $0) } ?? []
        selectedID = UserDefaults.standard.string(forKey: "selectedWorkspace").flatMap(UUID.init)
    }

    var selected: Workspace? { workspaces.first { $0.id == selectedID } ?? workspaces.first }

    static func chooseFolder() -> URL? {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.prompt = "Choose"
        return p.runModal() == .OK ? p.url : nil
    }

    func add() {
        guard let url = Self.chooseFolder() else { return }
        let w = Workspace(name: url.lastPathComponent, path: url.path)
        workspaces.append(w)
        selectedID = w.id
    }

    func remove(_ id: UUID) {
        workspaces.removeAll { $0.id == id }
        if selectedID == id { selectedID = workspaces.first?.id }
    }
}

private struct FileEntry: Identifiable, Hashable {
    var url: URL
    var isFolder: Bool
    var id: URL { url }
    var name: String { url.lastPathComponent }
    var symbol: String {
        if isFolder { return "folder" }
        switch url.pathExtension.lowercased() {
        case "rnote", "xopp": return "scribble"
        case "pdf": return "doc.text"
        default: return "photo"
        }
    }
}

/// Sidebar: files of the selected workspace folder.
struct WorkspaceSidebar: View {
    let state: EditorState
    @State private var store = WorkspaceStore.shared
    @State private var folder: URL?
    @State private var entries: [FileEntry] = []
    @State private var selection = Set<URL>()
    @State private var renaming: URL?
    @State private var newName = ""
    @State private var creatingFolder = false

    private var root: URL? { store.selected?.url }

    var body: some View {
        Group {
            if store.workspaces.isEmpty {
                ContentUnavailableView {
                    Label("No Workspace", systemImage: "folder.badge.plus")
                } description: {
                    Text("A workspace gives quick access to a folder of notes.")
                } actions: {
                    Button("Add Workspace…") { store.add() }
                }
            } else {
                List(selection: $selection) {
                    ForEach(entries) { e in
                        Label(e.name, systemImage: e.symbol)
                            .lineLimit(1)
                            .draggable(e.url)
                    }
                }
                .contextMenu(forSelectionType: URL.self) { urls in menu(for: urls) } primaryAction: { urls in urls.forEach(open) }
                .overlay { if entries.isEmpty { ContentUnavailableView("Empty Folder", systemImage: "folder") } }
                .safeAreaInset(edge: .top, spacing: 0) { header }
            }
        }
        .onAppear { reset() }
        .onChange(of: store.selectedID) { reset() }
        .onChange(of: store.workspaces) { reset() }
        .onChange(of: folder) { reload() }
        .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Rename") { rename() }
            Button("Cancel", role: .cancel) {}
        }
        .alert("New Folder", isPresented: $creatingFolder) {
            TextField("Name", text: $newName)
            Button("Create") { createFolder() }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var header: some View {
        HStack {
            Menu {
                ForEach(store.workspaces) { w in
                    Button { store.selectedID = w.id } label: { Label(w.name, systemImage: w.symbol) }
                }
                Divider()
                Button("Add Workspace…") { store.add() }
            } label: {
                Label(store.selected?.name ?? "Workspace", systemImage: store.selected?.symbol ?? "folder")
                    .foregroundStyle(store.selected?.color.color ?? .primary)
            }
            .menuStyle(.borderlessButton)
            Spacer()
            Button { folder = folder?.deletingLastPathComponent() } label: { Image(systemName: "chevron.up") }
                .help("Go to enclosing folder")
                .disabled(folder == nil || folder == root)
            Button { newName = ""; creatingFolder = true } label: { Image(systemName: "folder.badge.plus") }.help("New Folder")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.bar)
    }

    @ViewBuilder private func menu(for urls: Set<URL>) -> some View {
        if let url = urls.first, urls.count == 1 {
            Button("Open") { open(url) }
            Button("Rename…") { newName = url.lastPathComponent; renaming = url }
            Button("Duplicate") { duplicate(url) }
            Divider()
            Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            Button("Move to Trash", role: .destructive) { trash(urls) }
        } else if !urls.isEmpty {
            Button("Move to Trash", role: .destructive) { trash(urls) }
        } else {
            Button("New Folder…") { newName = ""; creatingFolder = true }
        }
    }

    private func reset() {
        folder = root
        reload()
    }

    private func reload() {
        guard let folder else { entries = []; return }
        let keys: [URLResourceKey] = [.isDirectoryKey, .contentTypeKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: .skipsHiddenFiles)) ?? []
        entries = urls.compactMap { u in
            let v = try? u.resourceValues(forKeys: Set(keys))
            if v?.isDirectory == true { return FileEntry(url: u, isFolder: true) }
            let ext = u.pathExtension.lowercased()
            guard ext == "rnote" || ext == "xopp" || ext == "pdf" || ext == "svg" || v?.contentType?.conforms(to: .image) == true else { return nil }
            return FileEntry(url: u, isFolder: false)
        }
        .sorted { ($0.isFolder ? 0 : 1, $0.name.lowercased()) < ($1.isFolder ? 0 : 1, $1.name.lowercased()) }
    }

    private func open(_ url: URL) {
        if entries.first(where: { $0.url == url })?.isFolder == true { folder = url }
        else if url.pathExtension.lowercased() == "rnote" {
            NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, error in
                if let error { NSApp.presentError(error) }
            }
        } else { state.importFile(url) }
    }

    private func rename() {
        guard let url = renaming, !newName.isEmpty else { return }
        perform { try FileManager.default.moveItem(at: url, to: url.deletingLastPathComponent().appendingPathComponent(newName)) }
    }

    private func duplicate(_ url: URL) {
        let dir = url.deletingLastPathComponent(), stem = url.deletingPathExtension().lastPathComponent, ext = url.pathExtension
        var n = 1, dest: URL
        repeat {
            dest = dir.appendingPathComponent(ext.isEmpty ? "\(stem) copy \(n)" : "\(stem) copy \(n).\(ext)")
            n += 1
        } while FileManager.default.fileExists(atPath: dest.path)
        perform { try FileManager.default.copyItem(at: url, to: dest) }
    }

    private func trash(_ urls: Set<URL>) {
        perform { for u in urls { try FileManager.default.trashItem(at: u, resultingItemURL: nil) } }
    }

    private func createFolder() {
        guard let folder, !newName.isEmpty else { return }
        perform { try FileManager.default.createDirectory(at: folder.appendingPathComponent(newName), withIntermediateDirectories: false) }
    }

    private func perform(_ body: () throws -> Void) {
        do { try body() } catch { state.error = error.localizedDescription }
        reload()
    }
}

/// Settings tab: manage the workspace list.
struct WorkspaceSettings: View {
    @State private var store = WorkspaceStore.shared
    @State private var selection: UUID?

    var body: some View {
        HSplitView {
            List(selection: $selection) {
                ForEach(store.workspaces) { w in Label(w.name, systemImage: w.symbol).foregroundStyle(w.color.color).tag(w.id) }
                    .onMove { store.workspaces.move(fromOffsets: $0, toOffset: $1) }
            }
            .frame(minWidth: 160, maxWidth: 220)
            .safeAreaInset(edge: .bottom) {
                HStack {
                    Button { store.add(); selection = store.selectedID } label: { Image(systemName: "plus") }
                    Button { if let s = selection { store.remove(s); selection = nil } } label: { Image(systemName: "minus") }.disabled(selection == nil)
                    Spacer()
                }.buttonStyle(.borderless).padding(8)
            }
            Group {
                if let i = store.workspaces.firstIndex(where: { $0.id == selection }) {
                    @Bindable var s = store
                    Form {
                        TextField("Name", text: $s.workspaces[i].name)
                        Picker("Icon", selection: $s.workspaces[i].symbol) {
                            ForEach(WorkspaceStore.symbols, id: \.self) { Label($0, systemImage: $0).labelStyle(.iconOnly).tag($0) }
                        }
                        ColorPicker("Colour", selection: Binding(get: { store.workspaces[i].color.color }, set: { store.workspaces[i].color = RGBA($0) }), supportsOpacity: false)
                        LabeledContent("Folder") {
                            HStack {
                                Text(store.workspaces[i].path).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                                Button("Choose…") { if let u = WorkspaceStore.chooseFolder() { store.workspaces[i].path = u.path } }
                            }
                        }
                    }
                    .formStyle(.grouped)
                } else {
                    ContentUnavailableView("No Workspace Selected", systemImage: "folder")
                }
            }
            .frame(minWidth: 300)
        }
    }
}
