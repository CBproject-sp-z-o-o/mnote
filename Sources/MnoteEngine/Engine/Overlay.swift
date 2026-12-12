// mnote — GPL-3.0-or-later. What the app draws above the tiles, plus the engine's input/output event types.
import CoreGraphics
import Foundation
import MnoteCore

public struct KeyEvent: Sendable, Hashable {
    public enum Key: Sendable, Hashable { case escape, enter, delete, backspace, tab, space, up, down, left, right, character(Character) }
    public var key: Key
    public var modifiers: Modifiers
    public init(_ key: Key, modifiers: Modifiers = []) { self.key = key; self.modifiers = modifiers }
    /// Ctrl or Cmd (Rnote's "KeyboardCtrl").
    var ctrl: Bool { !modifiers.isDisjoint(with: [.control, .command]) }
}

public enum EngineEvent: Sendable, Hashable {
    public enum Phase: Sendable, Hashable { case began, moved, ended }
    /// `isMarker` strokes use the marker sound.
    case brushStroke(Phase, isMarker: Bool)
    case typewriterKey
}

public struct LaserPoint: Sendable, Hashable {
    public var pos: CGPoint
    public var time: TimeInterval
    /// First point of a stroke (do not connect it to the previous point).
    public var isStart: Bool
    public static let fadeDuration: TimeInterval = 1
    /// 1 when fresh, 0 after `fadeDuration`.
    public func opacity(at now: TimeInterval) -> Double { max(0, min(1, 1 - (now - time) / Self.fadeDuration)) }
}

public struct SelectionOverlay: Sendable {
    public var keys: [StrokeKey]
    public var bounds: CGRect
    /// Corner handles in the order top-left, top-right, bottom-right, bottom-left (outside the bounds, touching the corner).
    public var resizeHandles: [CGRect]
    /// Rotate handle (a circle inscribed in this rect), on the right of the bounds like Rnote.
    public var rotateHandle: CGRect
    /// Shown while rotating.
    public var rotationCenter: CGPoint?
}

public struct Overlay: Sendable {
    /// Live preview strokes: predicted brush tail, shaper preview shapes.
    public var strokes: [Stroke] = []
    public var selection: SelectionOverlay?
    /// Eraser square (hover or active).
    public var eraser: CGRect?
    /// While selecting: polygon / path / rectangle corners (first and last point) / single point.
    public var lasso: [CGPoint] = []
    public var lassoStyle: SelectorStyle?
    public var laser: [LaserPoint] = []
    /// Shaper construction points (staged bezier points, polyline vertices, line ends).
    public var shaperPoints: [CGPoint] = []
    /// Box of the text stroke being edited.
    public var typewriterBox: CGRect?
    /// Vertical space tool: y where the drag started and the current y.
    public var verticalSpace: (start: Double, current: Double)?
}
