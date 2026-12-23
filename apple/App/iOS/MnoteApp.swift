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
                DocumentRoot()
                    .ignoresSafeArea()
            }
        }
    }
#endif
