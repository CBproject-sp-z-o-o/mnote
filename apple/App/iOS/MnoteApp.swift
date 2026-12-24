#if os(iOS)
    import MnoteCore
    import MnoteEngine
    import SwiftUI

    @main
    struct MnoteApp: App {
        init() {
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
        }
    }
#endif
