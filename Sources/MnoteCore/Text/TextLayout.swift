// mnote — GPL-3.0-or-later.
// FROZEN SEAM shared by geometry (bounds), rendering and the typewriter.
#if canImport(AppKit)
import AppKit
typealias PlatformFont = NSFont
typealias PlatformFontDescriptor = NSFontDescriptor
#else
import UIKit
typealias PlatformFont = UIFont
typealias PlatformFontDescriptor = UIFontDescriptor
#endif
import CoreText
import Foundation

extension TextStroke {
    /// Attributed string (CoreText attributes) built from text + text_style + ranged attributes.
    public var attributedString: NSAttributedString {
        let st = textStyle
        let out = NSMutableAttributedString(string: text)
        let para = NSMutableParagraphStyle()
        para.alignment = switch st.alignment { case .start: .left; case .center: .center; case .end: .right; case .fill: .justified }
        let n = out.length
        // Style per segment between all range boundaries; later attributes override earlier ones.
        let ranged = st.rangedTextAttributes.map { ($0.range.nsRange(in: text), $0.attribute) }.filter { $0.0.length > 0 }
        var cuts = Set([0, n])
        for (r, _) in ranged { cuts.insert(r.location); cuts.insert(min(n, r.location + r.length)) }
        let sorted = cuts.sorted()
        for (a, b) in zip(sorted, sorted.dropFirst()) where b > a {
            var family = st.fontFamily, size = st.fontSize, weight = st.fontWeight
            var italic = st.fontStyle == .italic, color = st.color, underline = false, strike = false
            for (r, attr) in ranged where r.location <= a && r.location + r.length >= b {
                switch attr {
                case .fontFamily(let v): family = v
                case .fontSize(let v): size = v
                case .fontWeight(let v): weight = v
                case .textColor(let v): color = v
                case .fontStyle(let v): italic = v == .italic
                case .underline(let v): underline = v
                case .strikethrough(let v): strike = v
                }
            }
            var attrs: [NSAttributedString.Key: Any] = [
                .font: Self.font(family: family, size: size, weight: weight, italic: italic),
                NSAttributedString.Key(kCTForegroundColorAttributeName as String):
                    CGColor(srgbRed: color.r, green: color.g, blue: color.b, alpha: color.a),
                .paragraphStyle: para,
            ]
            if underline { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            if strike { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            out.setAttributes(attrs, range: NSRange(location: a, length: b - a))
        }
        return out
    }

    /// Laid-out size (width = maxWidth if set, else natural width).
    public var layoutSize: CGSize {
        let st = textStyle
        // An empty string still occupies one line.
        let str = text.isEmpty
            ? NSAttributedString(string: " ", attributes: [.font: Self.font(family: st.fontFamily, size: st.fontSize, weight: st.fontWeight, italic: st.fontStyle == .italic)])
            : attributedString
        let maxW = st.maxWidth.map { max($0, 1) }
        let sz = CTFramesetterSuggestFrameSizeWithConstraints(
            CTFramesetterCreateWithAttributedString(str), CFRange(location: 0, length: 0), nil,
            CGSize(width: maxW ?? CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude), nil)
        return CGSize(width: maxW ?? (text.isEmpty ? 0 : ceil(sz.width)), height: ceil(sz.height))
    }

    static func font(family: String, size: Double, weight: UInt16, italic: Bool) -> PlatformFont {
        let w = nsWeight(weight)
        let sys = PlatformFont.systemFont(ofSize: size, weight: w)
        var f: PlatformFont
        switch family.lowercased() {
        case "serif": f = sys.fontDescriptor.withDesign(.serif).flatMap { PlatformFont(descriptor: $0, size: size) } ?? sys
        case "monospace": f = PlatformFont.monospacedSystemFont(ofSize: size, weight: w)
        case "sans-serif", "sans", "system-ui", "": f = sys
        default:
            let d = PlatformFontDescriptor(fontAttributes: [.family: family, .traits: [PlatformFontDescriptor.TraitKey.weight: w]])
            #if canImport(AppKit)
            f = PlatformFont(descriptor: d, size: size) ?? sys
            #else
            f = PlatformFont(descriptor: d, size: size)
            #endif
        }
        if italic, let fi = italicVariant(f, size: size) { f = fi }
        return f
    }

    private static func italicVariant(_ f: PlatformFont, size: Double) -> PlatformFont? {
        let d = f.fontDescriptor
        #if canImport(AppKit)
        return PlatformFont(descriptor: d.withSymbolicTraits(d.symbolicTraits.union(.italic)), size: size)
        #else
        return d.withSymbolicTraits(d.symbolicTraits.union(.traitItalic)).map { PlatformFont(descriptor: $0, size: size) }
        #endif
    }

    /// CSS weight 100...900 to PlatformFont.Weight.
    private static func nsWeight(_ w: UInt16) -> PlatformFont.Weight {
        let table: [(Double, Double)] = [(100, -0.8), (200, -0.6), (300, -0.4), (400, 0), (500, 0.23), (600, 0.3), (700, 0.4), (800, 0.56), (900, 0.62)]
        let x = min(900, max(100, Double(w)))
        for (lo, hi) in zip(table, table.dropFirst()) where x <= hi.0 {
            return PlatformFont.Weight(lo.1 + (hi.1 - lo.1) * (x - lo.0) / (hi.0 - lo.0))
        }
        return .black
    }
}

extension Utf8Range {
    /// Converts Rnote UTF-8 byte offsets into an NSRange (UTF-16) within `text`. Offsets are clamped and
    /// snapped forward to the next character boundary.
    public func nsRange(in text: String) -> NSRange {
        let (a, b) = (Self.u16(forU8: start, in: text), Self.u16(forU8: end, in: text))
        return NSRange(location: a, length: max(0, b - a))
    }

    /// Converts an NSRange in `text` into UTF-8 byte offsets.
    public init(_ range: NSRange, in text: String) {
        self.init(start: Self.u8(forU16: range.location, in: text), end: Self.u8(forU16: range.location + range.length, in: text))
    }

    private static func u16(forU8 off: Int, in text: String) -> Int {
        var u8 = 0, u16 = 0
        for s in text.unicodeScalars {
            if u8 >= off { break }
            u8 += UTF8.width(s); u16 += UTF16.width(s)
        }
        return u16
    }

    private static func u8(forU16 off: Int, in text: String) -> Int {
        var u8 = 0, u16 = 0
        for s in text.unicodeScalars {
            if u16 >= off { break }
            u8 += UTF8.width(s); u16 += UTF16.width(s)
        }
        return u8
    }
}
