import CoreText
import Foundation

/// rnote's fonts, registered for this process so that the engine (CoreText) finds them.
nonisolated enum Fonts {
    static func register() {
        let urls = Bundle.main.urls(forResourcesWithExtension: "ttf", subdirectory: nil) ?? []
        // One at a time: registering a list is asynchronous, and a document opened right after
        // would be laid out in another font.
        for url in urls { CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil) }
    }
}
