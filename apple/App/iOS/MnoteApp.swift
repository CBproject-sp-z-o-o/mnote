#if os(iOS)
    import MnoteCore
    import SwiftUI

    @main
    struct MnoteApp: App {
        init() {
            Fonts.register()
        }

        var body: some Scene {
            WindowGroup {
                DocumentRoot()
                    .ignoresSafeArea()
            }
        }
    }
#endif
