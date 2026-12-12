// mnote — GPL-3.0-or-later. A native macOS port of Rnote.
import SwiftUI

@main
struct MnoteApp: App {
    var body: some Scene {
        DocumentGroup(editor: { (document: MnoteDocument) in
            DocumentEditorView(document: document).frame(minWidth: 600, minHeight: 400)
        }, makeDocument: { _, _ in MnoteDocument() })
    }
}
