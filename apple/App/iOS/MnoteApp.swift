#if os(iOS)
    import MnoteCore
    import MnoteEngine
    import SwiftUI

    @main
    struct MnoteApp: App {
        init() {
            #if DEBUG
                let arguments = ProcessInfo.processInfo.arguments
                if arguments.contains("-mnoteIsolated"), arguments.contains("-mnoteReset") {
                    // A test may have been killed with the drafts folder locked.
                    try? FileManager.default.setAttributes(
                        [.posixPermissions: 0o700],
                        ofItemAtPath: AppDirectories.support.appending(path: "Drafts").path)
                    try? FileManager.default.removeItem(at: AppDirectories.support)
                }
            #endif
            Fonts.register()
            EngineDocument.prewarm()
        }

        var body: some Scene {
            WindowGroup {
                Window()
            }
        }
    }

    /// One window: the files it is asked to open, at launch or later, go to its controller.
    private struct Window: View {
        @State private var opening: URL?

        var body: some View {
            DocumentRoot(opening: $opening)
                .ignoresSafeArea()
                .onOpenURL { opening = $0 }
                // A window which is there takes the file; none is added for it.
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        }
    }
#endif
