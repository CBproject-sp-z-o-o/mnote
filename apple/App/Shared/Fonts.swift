import CoreText
import Foundation

/// rnote's fonts, registered for this process so that the engine (CoreText) finds them.
nonisolated enum Fonts {
    static func register() {
        let urls = Bundle.main.urls(forResourcesWithExtension: "ttf", subdirectory: nil) ?? []
        CTFontManagerRegisterFontURLs(urls as CFArray, .process, true, nil)
    }
}
