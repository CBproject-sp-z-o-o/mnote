// mnote — GPL-3.0-or-later. Typewriter: a transient UITextView over the text stroke being edited.
import UIKit
import MnoteCore
import MnoteEngine

final class TextEditorView: UITextView {
    var onToggle: ((TextToggle) -> Void)?

    override var keyCommands: [UIKeyCommand]? {
        [("b", #selector(bold)), ("i", #selector(italic)), ("u", #selector(underline))].map {
            let c = UIKeyCommand(input: $0.0, modifierFlags: .command, action: $0.1)
            c.wantsPriorityOverSystemBehavior = true
            return c
        }
    }
    @objc private func bold() { onToggle?(.bold) }
    @objc private func italic() { onToggle?(.italic) }
    @objc private func underline() { onToggle?(.underline) }
}

struct TextEditor {
    let key: StrokeKey
    let view: TextEditorView
    var zoom: Double
}

private let ctForeground = NSAttributedString.Key(kCTForegroundColorAttributeName as String)

extension CanvasView: UITextViewDelegate {
    /// Creates, moves or removes the text view to match `engine.editingText`.
    func syncEditor() {
        let key = engine.editingText
        if key != editor?.key {
            if let old = editor {
                old.view.removeFromSuperview()
                editor = nil
                becomeFirstResponder()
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
            e.view.frame = CGRect(origin: o, size: CGSize(width: w, height: max(e.view.frame.height, 10)))
            fitEditor(e.view)
        }
    }

    private func makeEditor(_ key: StrokeKey, _ t: TextStroke) {
        let tv = TextEditorView(usingTextLayoutManager: true)
        tv.backgroundColor = .clear
        tv.isScrollEnabled = false
        tv.textContainerInset = .zero
        tv.textContainer.lineFragmentPadding = 0
        tv.allowsEditingTextAttributes = true
        tv.delegate = self
        tv.onToggle = { [ref = WeakRef(self)] in ref.value?.toggleText($0) }
        let e = TextEditor(key: key, view: tv, zoom: engine.camera.zoom)
        editor = e
        addSubview(tv)
        reload(e, t)
        tv.becomeFirstResponder()
        tv.selectedRange = NSRange(location: tv.text.utf16.count, length: 0)
    }

    private func fitEditor(_ tv: UITextView) {
        let h = tv.sizeThatFits(CGSize(width: tv.frame.width, height: .greatestFiniteMagnitude)).height
        tv.frame.size.height = max(h, tv.font.map { $0.pointSize * 1.3 } ?? 20)
    }

    /// Fills the view from the stroke (fonts scaled by the zoom).
    private func reload(_ e: TextEditor, _ t: TextStroke) {
        let tv = e.view
        let sel = tv.selectedRange
        tv.textStorage.setAttributedString(viewString(t, zoom: e.zoom))
        var probe = t
        probe.text = " "
        probe.textStyle.rangedTextAttributes = []
        tv.typingAttributes = viewString(probe, zoom: e.zoom).attributes(at: 0, effectiveRange: nil)
        let n = tv.text.utf16.count
        tv.selectedRange = NSRange(location: min(sel.location, n), length: min(sel.length, max(0, n - sel.location)))
        fitEditor(tv)
    }

    private func viewString(_ t: TextStroke, zoom: Double) -> NSAttributedString {
        let src = t.attributedString
        let out = NSMutableAttributedString(string: src.string)
        src.enumerateAttributes(in: NSRange(location: 0, length: src.length), options: []) { attrs, range, _ in
            var a: [NSAttributedString.Key: Any] = [:]
            if let f = attrs[.font] as? UIFont { a[.font] = UIFont(descriptor: f.fontDescriptor, size: f.pointSize * zoom) }
            if let c = attrs[ctForeground], CFGetTypeID(c as CFTypeRef) == CGColor.typeID { a[.foregroundColor] = UIColor(cgColor: c as! CGColor) }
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
            if let f = attrs[.font] as? UIFont {
                let traits = f.fontDescriptor.symbolicTraits
                let w = (f.fontDescriptor.object(forKey: .traits) as? [UIFontDescriptor.TraitKey: Any])?[.weight] as? Double ?? 0
                let bold = traits.contains(.traitBold) || w >= 0.4
                let italic = traits.contains(.traitItalic)
                if bold != baseBold { add(.fontWeight(bold ? 700 : 500)) }
                if italic != baseItalic { add(.fontStyle(italic ? .italic : .regular)) }
                let size = f.pointSize / zoom
                if abs(size - base.fontSize) > 0.01 { add(.fontSize(size)) }
            }
            if let u = attrs[.underlineStyle] as? Int, u != 0 { add(.underline(true)) }
            if let s = attrs[.strikethroughStyle] as? Int, s != 0 { add(.strikethrough(true)) }
            if let c = attrs[.foregroundColor] as? UIColor {
                var (r, g, b, a) = (CGFloat(0), CGFloat(0), CGFloat(0), CGFloat(1))
                c.getRed(&r, green: &g, blue: &b, alpha: &a)
                if abs(r - base.color.r) + abs(g - base.color.g) + abs(b - base.color.b) > 0.01 { add(.textColor(RGBA(r: r, g: g, b: b, a: a))) }
            }
        }
        return out
    }

    // MARK: UITextViewDelegate

    func textViewDidChange(_ tv: UITextView) {
        guard let e = editor, case .text(let t)? = engine.store.strokes[e.key] else { return }
        engine.updateText(e.key, text: tv.textStorage.string, rangedAttributes: rangedAttributes(tv.textStorage, base: t.textStyle, zoom: e.zoom))
        fitEditor(tv)
        sync()
    }

    func toggleText(_ toggle: TextToggle) {
        guard let e = editor else { return }
        let sel = e.view.selectedRange
        engine.toggleTextStyle(toggle, range: sel.length > 0 ? Utf8Range(sel, in: e.view.text) : nil)
        if case .text(let t)? = engine.store.strokes[e.key] { reload(e, t) }
        sync()
    }
}
