// mnote — GPL-3.0-or-later.
// Runs the built `mnote-cli` binary (found next to the test bundle or in .build/*/debug). Skipped when it has not been built.
import Foundation
import MnoteCore
import PDFKit
import Testing
@testable import MnoteIO

private func cliBinary() -> URL? {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let candidates = [Bundle.allBundles.map { $0.bundleURL.deletingLastPathComponent().appendingPathComponent("mnote-cli") },
                      [root.appendingPathComponent(".build/debug/mnote-cli"), root.appendingPathComponent(".build/arm64-apple-macosx/debug/mnote-cli")]].flatMap { $0 }
    return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
}

@discardableResult
private func run(_ bin: URL, _ args: [String]) throws -> (status: Int32, out: String) {
    let p = Process(), pipe = Pipe()
    p.executableURL = bin
    p.arguments = args
    p.standardOutput = pipe
    p.standardError = pipe
    p.standardInput = FileHandle.nullDevice
    try p.run()
    let out = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: out, as: UTF8.self))
}

@Suite struct CLITests {
    @Test func createTestThumbnailAndExports() throws {
        guard let bin = cliBinary() else { return }
        let dir = Make.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let note = dir.appendingPathComponent("doc.rnote").path
        #expect(try run(bin, ["create", note]).status == 0)
        #expect(try run(bin, ["test", note]).status == 0)
        #expect(try run(bin, ["test", dir.appendingPathComponent("missing.rnote").path]).status != 0)

        // a real document
        let full = dir.appendingPathComponent("full.rnote")
        try RnoteFile.encode(Make.store()).write(to: full)

        let thumb = dir.appendingPathComponent("t.png").path
        #expect(try run(bin, ["thumbnail", full.path, thumb, "-s", "64"]).status == 0)
        let (tw, th) = try #require(Make.imageSize(Data(contentsOf: URL(fileURLWithPath: thumb))))
        #expect(max(tw, th) <= 64 && max(tw, th) >= 63)

        // doc: by format (extension derived from the rnote file) and by output file
        #expect(try run(bin, ["export", "doc", "-f", "pdf", full.path]).status == 0)
        let pdf = try #require(PDFDocument(url: dir.appendingPathComponent("full.pdf")))
        #expect(pdf.pageCount == 2)
        let svgOut = dir.appendingPathComponent("o.svg")
        #expect(try run(bin, ["export", "doc", "-o", svgOut.path, "--no-pattern", "--no-background", full.path]).status == 0)
        #expect(Make.wellFormedXML(try Data(contentsOf: svgOut)))
        #expect(try run(bin, ["export", "doc", "-o", dir.appendingPathComponent("o.xopp").path, full.path]).status == 0)
        #expect(try run(bin, ["export", "doc", full.path]).status != 0) // needs -o or -f

        // conflicts
        let again = try run(bin, ["export", "doc", "-f", "pdf", "--on-conflict", "suffix", full.path])
        #expect(again.status == 0 && FileManager.default.fileExists(atPath: dir.appendingPathComponent("full_1.pdf").path))
        #expect(try run(bin, ["export", "doc", "-f", "pdf", "--on-conflict", "skip", full.path]).out.contains("Skipped"))
        #expect(try run(bin, ["export", "doc", "-f", "pdf", full.path]).status != 0) // ask without a tty

        // doc-pages
        let pagesDir = dir.appendingPathComponent("pages")
        try FileManager.default.createDirectory(at: pagesDir, withIntermediateDirectories: true)
        #expect(try run(bin, ["export", "doc-pages", "-o", pagesDir.path, "-s", "pg", "-f", "png", "--bitmap-scalefactor", "0.25", full.path]).status == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: pagesDir.path).sorted() == ["pg - page 1.png", "pg - page 2.png"])

        // selection
        let selAll = dir.appendingPathComponent("all.png")
        #expect(try run(bin, ["export", "selection", "all", "-o", selAll.path, "--margin", "0", full.path]).status == 0)
        #expect(Make.imageSize(try Data(contentsOf: selAll)) != nil)
        let selRect = dir.appendingPathComponent("rect.svg")
        #expect(try run(bin, ["export", "selection", "rect", "0", "0", "700", "500", "-o", selRect.path, full.path]).status == 0)
        #expect(Make.wellFormedXML(try Data(contentsOf: selRect)))
        #expect(try run(bin, ["export", "selection", "rect", "5000", "5000", "10", "10", "-f", "svg", "--on-conflict", "overwrite", full.path]).status != 0) // nothing selected
    }

    @Test func importXopp() throws {
        guard let bin = cliBinary() else { return }
        let dir = Make.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var p = DocExportPrefs()
        p.format = .xopp
        let xopp = dir.appendingPathComponent("in.xopp")
        try Exporter.exportDocument(Make.store(), title: "in", prefs: p).write(to: xopp)
        let note = dir.appendingPathComponent("out.rnote")
        let r = try run(bin, ["import", note.path, "-i", xopp.path, "--xopp-dpi", "96"])
        #expect(r.status == 0)
        let back = try RnoteFile.decode(Data(contentsOf: note))
        #expect(back.brushCount == 3)
        #expect(try run(bin, ["import", note.path, "-i", dir.appendingPathComponent("nope.xopp").path]).status != 0)
    }
}
