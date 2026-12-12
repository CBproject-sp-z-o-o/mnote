// mnote — GPL-3.0-or-later.
// FROZEN SEAM shared by geometry (bounds), rendering and the typewriter. WP3 implements the bodies.
import CoreGraphics
import Foundation

extension TextStroke {
    /// Attributed string (CoreText attributes) built from text + text_style + ranged attributes.
    public var attributedString: NSAttributedString { NSAttributedString(string: text) }
    /// Laid-out size (width = maxWidth if set, else natural width).
    public var layoutSize: CGSize { .zero }
}

extension Utf8Range {
    /// Converts Rnote UTF-8 byte offsets into an NSRange (UTF-16) within `text`.
    public func nsRange(in text: String) -> NSRange { NSRange(location: 0, length: 0) }
    /// Converts an NSRange in `text` into UTF-8 byte offsets.
    public init(_ range: NSRange, in text: String) { self.init(start: 0, end: 0) }
}
