// mnote — GPL-3.0-or-later. Typewriter: a transient NSTextView over the text stroke being edited.
import AppKit
import MnoteCore
import MnoteEngine

final class TextEditorView: NSTextView {
    var onToggle: ((TextToggle) -> Void)?

    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        let f = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if f == .command, let c = e.charactersIgnoringModifiers {
            switch c {
            case "b": onToggle?(.bold); return true
            case "i": onToggle?(.italic); return true
            case "u": onToggle?(.underline); return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: e)
    }
}

struct TextEditor {
    let key: StrokeKey
    let view: TextEditorView
    var zoom: Double
}

private let ctForeground = NSAttributedString.Key(kCTForegroundColorAttributeName as String)

extension CanvasView: NSTextViewDelegate {
    /// Creates, moves or removes the text view to match `engine.editingText`.
    func syncEditor() {
        let key = engine.editingText
        if key != editor?.key {
            if let old = editor {
                let hadFocus = window?.firstResponder === old.view
                old.view.removeFromSuperview()
                editor = nil
                if hadFocus { window?.makeFirstResponder(self) }
            }
            if let key, case .text(let t)? = engine.store.strokes[key] { makeEditor(key, t) }
        }
        guard var e = editor, case .text(let t)? = engine.store.strokes[e.key] else { return }
        let z = engine.camera.zoom
        if e.zoom != z {
            e.zoom = z
            editor = e
            reload(e, t)
        }
        let o = viewPoint(CGPoint(x: t.affine.tx, y: t.affine.ty))
        let w = max((t.textStyle.maxWidth ?? 0) * z, 40)
        if e.view.frame.origin != o || e.view.frame.width != w {
            e.view.setFrameOrigin(o)
            e.view.setFrameSize(NSSize(width: w, height: max(e.view.frame.height, 10)))
            fitEditor(e.view)
        }
    }

    private func makeEditor(_ key: StrokeKey, _ t: TextStroke) {
        let tv = TextEditorView(frame: .zero, textContainer: nil)
        _ = tv.textLayoutManager // TextKit 2
        tv.drawsBackground = false
        tv.isRichText = true
        tv.allowsUndo = false
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.textContainerInset = .zero
        tv.textContainer?.lineFragmentPadding = 0
        tv.textContainer?.widthTracksTextView = true
        tv.delegate = self
        tv.onToggle = { [ref = WeakRef(self)] in ref.value?.toggleText($0) }
        let e = TextEditor(key: key, view: tv, zoom: engine.camera.zoom)
        editor = e
        addSubview(tv)
        reload(e, t)
        window?.makeFirstResponder(tv)
        tv.setSelectedRange(NSRange(location: tv.string.utf16.count, length: 0))
    }

    private func fitEditor(_ tv: NSTextView) {
        guard let lm = tv.textLayoutManager, let cm = lm.textContentManager else { return }
        lm.ensureLayout(for: cm.documentRange)
        let h = lm.usageBoundsForTextContainer.height
        tv.setFrameSize(NSSize(width: tv.frame.width, height: max(h, tv.font.map { $0.pointSize * 1.3 } ?? 20)))
    }

    /// Fills the view from the stroke (fonts scaled by the zoom).
    private func reload(_ e: TextEditor, _ t: TextStroke) {
        let tv = e.view
        let sel = tv.selectedRange()
        tv.textStorage?.setAttributedString(viewString(t, zoom: e.zoom))
        var probe = t
        probe.text = " "
        probe.textStyle.rangedTextAttributes = []
        tv.typingAttributes = viewString(probe, zoom: e.zoom).attributes(at: 0, effectiveRange: nil)
        let n = tv.string.utf16.count
        tv.setSelectedRange(NSRange(location: min(sel.location, n), length: min(sel.length, max(0, n - sel.location))))
        fitEditor(tv)
    }

    private func viewString(_ t: TextStroke, zoom: Double) -> NSAttributedString {
        let src = t.attributedString
        let out = NSMutableAttributedString(string: src.string)
        src.enumerateAttributes(in: NSRange(location: 0, length: src.length), options: []) { attrs, range, _ in
            var a: [NSAttributedString.Key: Any] = [:]
            if let f = attrs[.font] as? NSFont { a[.font] = NSFont(descriptor: f.fontDescriptor, size: f.pointSize * zoom) }
            if let c = attrs[ctForeground], CFGetTypeID(c as CFTypeRef) == CGColor.typeID, let ns = NSColor(cgColor: c as! CGColor) { a[.foregroundColor] = ns }
            if let p = attrs[.paragraphStyle] { a[.paragraphStyle] = p }
            if let u = attrs[.underlineStyle] { a[.underlineStyle] = u }
            if let s = attrs[.strikethroughStyle] { a[.strikethroughStyle] = s }
            out.setAttributes(a, range: range)
        }
        return out
    }

    /// NSAttributedString attributes -> ranged attributes (UTF-8 offsets), relative to the stroke's base style.
    private func rangedAttributes(_ storage: NSTextStorage, base: TextStyle, zoom: Double) -> [RangedTextAttribute] {
        let text = storage.string
        let baseBold = base.fontWeight >= 600, baseItalic = base.fontStyle == .italic
        var out: [RangedTextAttribute] = []
        storage.enumerateAttributes(in: NSRange(location: 0, length: storage.length), options: []) { attrs, range, _ in
            let r = Utf8Range(range, in: text)
            func add(_ a: TextAttribute) { out.append(RangedTextAttribute(range: r, attribute: a)) }
            if let f = attrs[.font] as? NSFont {
                let traits = f.fontDescriptor.symbolicTraits
                let w = (f.fontDescriptor.object(forKey: .traits) as? [NSFontDescriptor.TraitKey: Any])?[.weight] as? Double ?? 0
                let bold = traits.contains(.bold) || w >= 0.4
                if bold != baseBold { add(.fontWeight(bold ? 700 : 500)) }
                if traits.contains(.italic) != baseItalic { add(.fontStyle(traits.contains(.italic) ? .italic : .regular)) }
                let size = f.pointSize / zoom
                if abs(size - base.fontSize) > 0.01 { add(.fontSize(size)) }
            }
            if let u = attrs[.underlineStyle] as? Int, u != 0 { add(.underline(true)) }
            if let s = attrs[.strikethroughStyle] as? Int, s != 0 { add(.strikethrough(true)) }
            if let c = (attrs[.foregroundColor] as? NSColor)?.usingColorSpace(.sRGB) {
                let rgba = RGBA(r: c.redComponent, g: c.greenComponent, b: c.blueComponent, a: c.alphaComponent)
                if abs(rgba.r - base.color.r) + abs(rgba.g - base.color.g) + abs(rgba.b - base.color.b) > 0.01 { add(.textColor(rgba)) }
            }
        }
        return out
    }

    // MARK: NSTextViewDelegate

    func textDidChange(_ n: Notification) {
        guard let e = editor, let storage = e.view.textStorage, case .text(let t)? = engine.store.strokes[e.key] else { return }
        engine.updateText(e.key, text: storage.string, rangedAttributes: rangedAttributes(storage, base: t.textStyle, zoom: e.zoom))
        fitEditor(e.view)
        sync()
    }

    func textView(_ tv: NSTextView, doCommandBy sel: Selector) -> Bool {
        guard sel == #selector(NSResponder.cancelOperation(_:)) else { return false }
        engine.endText()
        sync()
        return true
    }

    func toggleText(_ toggle: TextToggle) {
        guard let e = editor else { return }
        let sel = e.view.selectedRange()
        engine.toggleTextStyle(toggle, range: sel.length > 0 ? Utf8Range(sel, in: e.view.string) : nil)
        if case .text(let t)? = engine.store.strokes[e.key] { reload(e, t) }
        sync()
    }
}
