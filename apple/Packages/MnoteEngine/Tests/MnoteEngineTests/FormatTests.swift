import CoreGraphics
import CoreText
import Foundation
import ImageIO
import MnoteBindings
import Testing

@testable import MnoteEngine

/// A Xournal++ page with a black and a red stroke.
private let xopp =
    "H4sIAAAAAAACA32Q3W6DMAyF7/sUkXdZKZAUKEiEvsZuMwgQNY1RCFt5+yXAfrSLWbIs2zmfTlzfng9D3pWbNVoBjKZAZi9tJw1aJcAi"
    + "3JpT/cTFWWlI65T06AQcg2kijHJ6AdJro74xGQSN196o5nV/eD6TDtvloayvk31zqic5KPKhOz8KyKuc8mueVywNFkalh9ELKDNGy7K6FlmY"
    + "BsWbbO+Dw8V2xK9T8Dej0R2QFk109dIfET+xmrA32qoOkiA1clUu1Nk7vCviEY2ASdkfcbpFFB+eGM0YNMEQ2TIPyVPCj57H/pLWyU78F933"
    + "f9Cc8mJHb7gy1Igutv4XMvmyncRjxXpcvjl9Ao4bnKe7AQAA"

/// The pages as PNG, strokes only.
private func export(_ document: EngineDocument, scale: Double) async throws -> CGImage {
    let prefs = """
        {"with_background":false,"with_pattern":false,"export_format":"png","bitmap_scalefactor":\(scale)}
        """
    let pages = try await document.handle.export(spec: .pages(prefsJson: prefs))
    let source = try #require(pages.first.flatMap { CGImageSourceCreateWithData($0 as CFData, nil) })
    return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
}

private let width = 1600
private let height = 600

/// RGBA pixels of what `draw` puts into a canvas whose origin is the top left.
private func pixels(_ draw: (CGContext) -> Void) throws -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    try bytes.withUnsafeMutableBytes { buffer in
        let context = try #require(
            CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        draw(context)
    }
    return bytes
}

private func topLeft(_ image: CGImage, x: Double, y: Double, width w: Double, height h: Double)
    -> CGRect
{
    CGRect(x: x, y: Double(height) - y - h, width: w, height: h)
}

/// The share of inked pixels which the two have in common.
private func overlap(_ a: [UInt8], _ b: [UInt8]) -> Double {
    var both = 0
    var either = 0
    for i in stride(from: 3, to: a.count, by: 4) {
        let x = a[i] > 96
        let y = b[i] > 96
        if x && y { both += 1 }
        if x || y { either += 1 }
    }
    return either == 0 ? 0 : Double(both) / Double(either)
}

private let camera = MnoteCamera(
    offset_x: 0, offset_y: 0, zoom: 1, scale_factor: 2, width: 800, height: 300)

/// A text in `family`: as the canvas gets it, and as exported.
private func render(_ family: String) async throws -> (screen: [UInt8], export: [UInt8]) {
    let json = EngineCore().defaultConfigJson()
    let config = json.replacingOccurrences(
        of: #""font_family"\s*:\s*"[^"]*""#, with: "\"font_family\":\"\(family)\"",
        options: .regularExpression)
    #expect(config != json)
    let document = try EngineDocument(configJSON: config)
    document.setCamera(camera)
    let command = document.handle.insertText(
        text: "Sphinx of black quartz, 0123456789", position: DocPoint(x: 40, y: 40))
    _ = try await document.handle.flush()

    var screen: [UInt8] = []
    for _ in 0..<1000 where screen.isEmpty {
        try await Task.sleep(for: .milliseconds(5))
        guard let frame = document.frame(), frame.view.applied_command >= command,
            frame.placeholders.isEmpty, !frame.images.isEmpty
        else { continue }
        screen = try frame.withImages { images in
            try pixels { context in
                for image in images {
                    let data = Data(bytes: image.data, count: image.len)
                    let picture = CGImage(
                        width: Int(image.width), height: Int(image.height), bitsPerComponent: 8,
                        bitsPerPixel: 32, bytesPerRow: Int(image.width) * 4,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                        provider: CGDataProvider(data: data as CFData)!, decode: nil,
                        shouldInterpolate: true, intent: .defaultIntent)!
                    let q = image.quad
                    // Corners in document coordinates, two pixels to the unit.
                    context.draw(
                        picture,
                        in: topLeft(
                            picture, x: q.0 * 2, y: q.1 * 2, width: (q.4 - q.0) * 2,
                            height: (q.5 - q.1) * 2))
                }
            }
        }
    }
    let page = try await export(document, scale: 2)
    let exported = try pixels {
        $0.draw(
            page,
            in: topLeft(page, x: 0, y: 0, width: Double(page.width), height: Double(page.height)))
    }
    return (try #require(screen.isEmpty ? nil : screen), exported)
}

@Test(.timeLimit(.minutes(1))) func opensXopp() async throws {
    let data = try #require(Data(base64Encoded: xopp))
    let document = try await EngineDocument.open(data: data, kind: .xopp)
    let image = try await export(document, scale: 1)
    var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
    bytes.withUnsafeMutableBytes { buffer in
        CGContext(
            data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?
            .draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    }
    var red = 0
    var black = 0
    for i in stride(from: 0, to: bytes.count, by: 4) where bytes[i + 3] > 200 {
        if bytes[i] > 200, bytes[i + 1] < 60 { red += 1 }
        if bytes[i] < 40, bytes[i + 1] < 40, bytes[i + 2] < 40 { black += 1 }
    }
    #expect(red > 100)
    #expect(black > 100)
    // And it can be kept as rnote.
    let saved = try await document.handle.save(fileName: "from-xopp.rnote")
    _ = try await EngineDocument.open(data: saved.data)
}

@Test(.timeLimit(.minutes(2))) func bundledFontsRenderAsExported() async {
    // A process of its own: the engine keeps the list of fonts it first saw, so they must be there
    // before any document of any other test.
    await #expect(processExitsWith: .success) { try await checkBundledFonts() }
}

private func checkBundledFonts() async throws {
    // The app registers the same files at launch.
    let folder = URL(filePath: #filePath).appending(path: "../../../../../Resources/Fonts")
        .standardized
    let files = try FileManager.default.contentsOfDirectory(
        at: folder, includingPropertiesForKeys: nil
    ).filter { $0.pathExtension == "ttf" }
    #expect(files.count == 4)
    for file in files { CTFontManagerRegisterFontsForURL(file as CFURL, .process, nil) }
    let fallback = try await render("No Such Font Anywhere")
    for file in files {
        let descriptors = CTFontManagerCreateFontDescriptorsFromURL(file as CFURL) as? [CTFontDescriptor]
        let family = try #require(
            descriptors?.first.flatMap {
                CTFontDescriptorCopyAttribute($0, kCTFontFamilyNameAttribute) as? String
            })
        let text = try await render(family)
        let same = overlap(text.screen, text.export)
        let other = overlap(text.screen, fallback.screen)
        print("font \(family): screen/export \(same), screen/fallback \(other)")
        #expect(same > 0.75, "\(family) on screen differs from the export")
        #expect(other < 0.3, "\(family) looks like the fallback font")
    }
}
