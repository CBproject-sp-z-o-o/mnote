// mnote — GPL-3.0-or-later. Copy / cut / paste / delete / duplicate and file drops.
import AppKit
import UniformTypeIdentifiers
import MnoteCore
import MnoteEngine
import MnoteIO
import MnoteRender

extension CanvasView {
    static let strokesType = NSPasteboard.PasteboardType("dev.borovas.mnote.strokes")
    static let dropTypes: [NSPasteboard.PasteboardType] = [strokesType, .fileURL, .png, .tiff, .string]

    // MARK: Responder chain

    @objc func copy(_ sender: Any?) {
        if let c = engine.copySelection() { write(c) }
    }

    @objc func cut(_ sender: Any?) {
        if let c = engine.cutSelection() { write(c) }
        sync()
    }

    @objc func paste(_ sender: Any?) {
        let v = visibleDocRect
        if !insert(from: .general, at: CGPoint(x: v.minX + 40, y: v.minY + 40), center: CGPoint(x: v.midX, y: v.midY)) { NSSound.beep() }
        sync()
    }

    @objc func delete(_ sender: Any?) {
        engine.trashSelection()
        sync()
    }

    @objc func duplicate(_ sender: Any?) {
        engine.duplicateSelection()
        sync()
    }

    override func selectAll(_ sender: Any?) {
        engine.selectAll()
        sync()
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(copy(_:)), #selector(cut(_:)), #selector(delete(_:)), #selector(duplicate(_:)):
            return !engine.selection.isEmpty
        case #selector(paste(_:)):
            let pb = NSPasteboard.general
            return pb.canReadObject(forClasses: [NSURL.self, NSImage.self, NSString.self], options: nil) || pb.data(forType: Self.strokesType) != nil
        default:
            return true
        }
    }

    // MARK: Writing

    private func write(_ c: StrokeContent) {
        let item = NSPasteboardItem()
        if let d = try? c.encoded() { item.setData(d, forType: Self.strokesType) }
        if let b = c.bounds,
           let img = Renderer.renderImage(engine.store, rect: b, scale: 2, withBackground: false, withPattern: false, optimizePrinting: false),
           let png = NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:]) {
            item.setData(png, forType: .png)
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([item])
    }

    // MARK: Reading

    /// Inserts whatever the pasteboard holds. `at` = top-left for images and text, `center` = where copied strokes go (nil = keep).
    @discardableResult
    func insert(from pb: NSPasteboard, at pos: CGPoint, center: CGPoint? = nil) -> Bool {
        if let d = pb.data(forType: Self.strokesType), let c = try? StrokeContent.decode(d) {
            var target: CGPoint? = center
            if let b = c.bounds, b.intersects(visibleDocRect) { target = nil }
            engine.paste(c, at: target)
            return true
        }
        let size = ImageSizeOption.resize(ResizeOptions(document: engine.store.document, respectBorders: engine.config.respectBorders))
        var strokes: [Stroke] = []
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] {
            for url in urls {
                guard let data = try? Data(contentsOf: url) else { continue }
                if url.pathExtension.lowercased() == "pdf" {
                    let pages = (try? PdfImport.pages(from: data, at: pos, format: engine.store.document.config.format)) ?? []
                    strokes += pages.map { .bitmapImage($0) }
                } else if let s = try? ImageImport.stroke(from: data, at: pos, size: size) {
                    strokes.append(s)
                }
            }
        }
        if strokes.isEmpty, let data = pb.data(forType: .png) ?? pb.data(forType: .tiff), let s = try? ImageImport.stroke(from: data, at: pos, size: size) {
            strokes.append(s)
        }
        if !strokes.isEmpty {
            engine.insertStrokes(strokes)
            return true
        }
        if let text = pb.string(forType: .string), !text.isEmpty {
            let k = engine.beginText(at: pos)
            engine.updateText(k, text: text, rangedAttributes: [])
            engine.endText()
            return true
        }
        return false
    }

    // MARK: Drag & drop

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { .copy }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let p = docPoint(convert(sender.draggingLocation, from: nil))
        let ok = insert(from: sender.draggingPasteboard, at: p, center: p)
        sync()
        return ok
    }
}
