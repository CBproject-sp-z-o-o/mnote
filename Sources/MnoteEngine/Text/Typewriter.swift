// mnote — GPL-3.0-or-later. Model-level typewriter (rnote-engine pens/typewriter): an NSTextView overlay in the app
// edits the text and pushes it here; the engine keeps the stroke, history and hit-testing.
import CoreGraphics
import Foundation
import MnoteCore

public enum TextToggle: Sendable, Hashable { case bold, italic, underline, strikethrough }

extension Engine {
    static let boldWeight: UInt16 = 700
    static let regularWeight: UInt16 = 500

    /// A pen-down with the typewriter edits the text stroke under the pen, or starts a new one.
    func handleTypewriter(_ s: InputSample) {
        guard s.phase == .down else { return }
        if let k = textStroke(at: s.pos) { beginEditing(k) } else { _ = beginText(at: s.pos) }
    }

    /// Topmost text stroke containing `p`.
    public func textStroke(at p: CGPoint) -> StrokeKey? {
        topStroke(at: p) { if case .text = $0 { true } else { false } }
    }

    /// Starts a new (empty) text stroke at `p` (its top-left corner), using the typewriter style and text width.
    @discardableResult
    public func beginText(at p: CGPoint) -> StrokeKey {
        endText()
        clearSelection()
        var style = config.typewriter.textStyle
        style.maxWidth = config.typewriter.textWidth
        let key = insertStroke(.text(TextStroke(text: "", affine: CGAffineTransform(translationX: p.x, y: p.y), textStyle: style)))
        editingText = key
        textIsNew = true
        textChanged = false
        invalidateOverlay()
        return key
    }

    /// Edits an existing text stroke.
    public func beginEditing(_ key: StrokeKey) {
        guard case .text? = store.strokes[key] else { return }
        if editingText != key {
            endText()
            clearSelection()
            editingText = key
            textIsNew = false
            textChanged = false
        }
        invalidateOverlay()
    }

    /// Replaces the text and its ranged attributes (UTF-8 offsets, like Rnote).
    public func updateText(_ key: StrokeKey, text: String, rangedAttributes: [RangedTextAttribute]) {
        var typed = false
        modifyStroke(key) {
            guard case .text(var t) = $0 else { return }
            typed = t.text != text
            t.text = text
            t.textStyle.rangedTextAttributes = rangedAttributes
            $0 = .text(t)
        }
        textChanged = true
        if typed { emit(.typewriterKey) }
        invalidateOverlay()
    }

    /// Sets the text width of the stroke (default: the one being edited) and of future text.
    public func setTextWidth(_ width: Double, for key: StrokeKey? = nil) {
        let w = max(width, 0)
        config.typewriter.textWidth = w
        guard let key = key ?? editingText else { return }
        modifyStroke(key) {
            guard case .text(var t) = $0 else { return }
            t.textStyle.maxWidth = w
            $0 = .text(t)
        }
        textChanged = true
        invalidateOverlay()
    }

    /// Finishes editing: empty text is removed; changes become one history entry.
    public func endText() {
        guard let key = editingText else { return }
        editingText = nil
        defer { textChanged = false; textIsNew = false }
        guard case .text(let t)? = store.strokes[key] else { return }
        if t.text.isEmpty {
            removeStroke(key)
            guard textChanged, !textIsNew else { return }
        } else if !textChanged {
            return
        }
        resizeAutoexpand()
        record()
        invalidateOverlay()
    }

    // MARK: Style toggles

    /// Toggles bold / italic / underline / strikethrough. With a `range` (UTF-8 offsets of the selection) the ranged attribute
    /// of the edited text is toggled; without one bold and italic switch the typewriter style (and the edited stroke's base style)
    /// and underline / strikethrough apply to the whole edited text.
    public func toggleTextStyle(_ toggle: TextToggle, range: Utf8Range? = nil) {
        let key = editingText
        if range == nil, toggle == .bold || toggle == .italic {
            var style = config.typewriter.textStyle
            if toggle == .bold { style.fontWeight = style.fontWeight >= Self.boldWeight ? Self.regularWeight : Self.boldWeight }
            else { style.fontStyle = style.fontStyle == .italic ? .regular : .italic }
            config.typewriter.textStyle = style
            guard let key else { return }
            modifyStroke(key) {
                guard case .text(var t) = $0 else { return }
                if toggle == .bold { t.textStyle.fontWeight = style.fontWeight } else { t.textStyle.fontStyle = style.fontStyle }
                $0 = .text(t)
            }
            textChanged = true
            return
        }
        guard let key, case .text(let t)? = store.strokes[key] else { return }
        let r = range ?? Utf8Range(start: 0, end: t.text.utf8.count)
        guard r.end > r.start else { return }
        let attr: TextAttribute = switch toggle {
        case .bold: .fontWeight(Self.boldWeight)
        case .italic: .fontStyle(.italic)
        case .underline: .underline(true)
        case .strikethrough: .strikethrough(true)
        }
        let updated = Self.toggled(attr, over: r, in: t.textStyle.rangedTextAttributes)
        modifyStroke(key) {
            guard case .text(var t) = $0 else { return }
            t.textStyle.rangedTextAttributes = updated
            $0 = .text(t)
        }
        textChanged = true
    }

    /// Adds `attr` over `r`, or removes it from `r` when it already covers all of it.
    static func toggled(_ attr: TextAttribute, over r: Utf8Range, in attrs: [RangedTextAttribute]) -> [RangedTextAttribute] {
        let same = attrs.filter { $0.attribute == attr }
        var covered = r.start
        for a in same.sorted(by: { $0.range.start < $1.range.start }) where a.range.start <= covered { covered = max(covered, a.range.end) }
        guard covered >= r.end else { return attrs + [RangedTextAttribute(range: r, attribute: attr)] }
        var out = attrs.filter { $0.attribute != attr }
        for a in same {
            if a.range.start < r.start { out.append(.init(range: .init(start: a.range.start, end: min(a.range.end, r.start)), attribute: attr)) }
            if a.range.end > r.end { out.append(.init(range: .init(start: max(a.range.start, r.end), end: a.range.end), attribute: attr)) }
        }
        return out
    }
}
