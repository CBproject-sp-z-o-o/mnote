import CoreText
import SwiftUI

/// Launch arguments: `-input <file.rnote>` and optionally `-outDir <dir>` (default: Documents).
/// A relative input is resolved against Documents.
@MainActor @Observable
final class Renderer {
    var status = "no -input argument"
    var image: CGImage?

    func start() {
        let documents = URL.documentsDirectory
        let args = UserDefaults.standard
        guard let name = args.string(forKey: "input") else { return }
        let input = URL(filePath: name, relativeTo: documents)
        let out = args.string(forKey: "outDir").map { URL(filePath: $0) } ?? documents.appending(path: "out")
        status = "rendering \(input.lastPathComponent)"

        Self.registerBundledFonts()
        Task {
            let code = await Self.render(input: input, out: out)
            status = "\(input.lastPathComponent): \(code == 0 ? "ok" : "failed (\(code))")"
            let page = out.appending(path: "page-000.png") as CFURL
            image = CGImageSourceCreateWithURL(page, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
        }
    }

    @concurrent
    private static func render(input: URL, out: URL) async -> Int32 {
        let files = FileManager.default
        try? files.removeItem(at: out)
        try? files.createDirectory(at: out, withIntermediateDirectories: true)
        let code = mnote_spike_render(input.path(percentEncoded: false), out.path(percentEncoded: false))
        // written last: the script waits for it
        try? "\(code)\n".write(to: out.appending(path: "done"), atomically: true, encoding: .utf8)
        return code
    }

    private static func registerBundledFonts() {
        let fonts = Bundle.main.urls(forResourcesWithExtension: "ttf", subdirectory: "fonts") ?? []
        for url in fonts {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
        print("registered \(fonts.count) bundled fonts")
    }
}

@main
struct RenderHostApp: App {
    @State private var renderer = Renderer()

    var body: some Scene {
        WindowGroup {
            VStack {
                Text(renderer.status)
                if let image = renderer.image {
                    Image(decorative: image, scale: 1).resizable().scaledToFit()
                }
            }
            .padding()
            .frame(minWidth: 500, minHeight: 700)
            .task { renderer.start() }
        }
    }
}
