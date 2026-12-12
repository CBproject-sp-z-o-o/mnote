// mnote — GPL-3.0-or-later. Port of rnote-engine's Engine + PenHolder (no rendering, no UI).
import CoreGraphics
import Foundation
import MnoteCore
import Observation

/// Owns the document `Store`, the pen state machines and the undo history.
/// The AppKit canvas feeds `InputSample`s (document coordinates) and key events and draws `store` plus `overlay`.
@MainActor @Observable
public final class Engine {
    public internal(set) var store: Store
    /// Persisted settings; mutate freely (the next gesture picks changes up).
    public var config: PenConfig
    public internal(set) var penMode: PenMode = .pen
    /// Strokes selected by the selector, in selection order.
    public internal(set) var selection: [StrokeKey] = []
    public internal(set) var selectionBounds: CGRect?
    /// The text stroke being edited by the typewriter overlay.
    public internal(set) var editingText: StrokeKey?
    public internal(set) var laserTrail: [LaserPoint] = []
    public internal(set) var canUndo = false
    public internal(set) var canRedo = false
    var styleOverride: PenStyle?

    @ObservationIgnored public var onRecord: (() -> Void)?
    @ObservationIgnored public var onEvent: ((EngineEvent) -> Void)?

    // Pen states (non-persisted).
    @ObservationIgnored var brush: BrushState?
    @ObservationIgnored var shaper: ShaperState?
    @ObservationIgnored var eraser = EraserState()
    @ObservationIgnored var selector = SelectorState()
    @ObservationIgnored var tools = ToolsState()
    @ObservationIgnored var textChanged = false
    @ObservationIgnored var textIsNew = false
    @ObservationIgnored var toggleStyle: PenStyle?
    @ObservationIgnored var prevShortcutKey: ShortcutKey?
    @ObservationIgnored var buttonShortcut: ShortcutKey?
    // History: `historyIndex` is the live entry.
    @ObservationIgnored var history: [HistoryEntry] = []
    @ObservationIgnored var historyIndex = 0
    // Invalidation.
    @ObservationIgnored var dirtyRect: CGRect?
    @ObservationIgnored var dirtyAll = true
    @ObservationIgnored var lastOverlayBounds: CGRect?
    @ObservationIgnored var boundsCache: [StrokeKey: CGRect] = [:]

    public static let historyMaxLength = 100

    struct HistoryEntry { var strokes: Slotmap<Stroke>; var chrono: Slotmap<ChronoComponent>; var chronoCounter: UInt32 }

    public init(store: Store = Store(), config: PenConfig = .init()) {
        self.store = store
        self.config = config
        history = [snapshot()]
    }

    /// Replaces the content and clears the history.
    public func load(_ store: Store) {
        resetPenState()
        self.store = store
        history = [snapshot()]
        historyIndex = 0
        boundsCache.removeAll()
        updateHistoryFlags()
        invalidateAll()
    }

    // MARK: Pen style (Rnote PenHolder)

    /// The style in effect: a temporary shortcut override, else the style of the current pen mode.
    public var penStyle: PenStyle { styleOverride ?? baseStyle }
    var baseStyle: PenStyle { penMode == .pen ? config.penModePenStyle : config.penModeEraserStyle }

    /// Sets the style of the current pen mode.
    public func setPenStyle(_ style: PenStyle) {
        changeStyle(style)
        toggleStyle = nil
        prevShortcutKey = nil
    }

    public func setPenMode(_ mode: PenMode) {
        guard mode != penMode else { return }
        resetPenState()
        penMode = mode
        styleOverride = nil
    }

    private func changeStyle(_ style: PenStyle) {
        guard baseStyle != style else { return }
        resetPenState()
        if penMode == .pen { config.penModePenStyle = style } else { config.penModeEraserStyle = style }
    }

    private func setStyleOverride(_ style: PenStyle?) {
        guard styleOverride != style else { return }
        resetPenState()
        styleOverride = style
    }

    /// Ends whatever the current pen is doing: gesture, selection, text editing.
    func resetPenState() {
        cancelGesture()
        endText()
        clearSelection()
        tools = ToolsState()
        invalidateOverlay()
    }

    public func shortcut(_ key: ShortcutKey, pressed: Bool) {
        guard case .changePenStyle(let style, let mode)? = config.shortcuts[key] else { return }
        guard pressed else {
            if mode == .temporary { setStyleOverride(nil) }
            return
        }
        switch mode {
        case .temporary: setStyleOverride(style)
        case .permanent:
            toggleStyle = nil
            changeStyle(style)
        case .toggle:
            if let previous = toggleStyle {
                if prevShortcutKey != key {
                    changeStyle(style)
                } else {
                    toggleStyle = nil
                    changeStyle(previous)
                }
            } else {
                toggleStyle = baseStyle
                changeStyle(style)
            }
        case .disabled: break
        }
        prevShortcutKey = key
    }

    // MARK: Input

    public func handle(_ s: InputSample) {
        if s.phase == .down || s.phase == .proximity || !isGestureActive {
            setPenMode(config.lockPen ? .pen : config.lockEraser ? .eraser : s.device == .eraser ? .eraser : .pen)
        }
        if s.phase == .down, let key = Self.buttonShortcutKey(for: s) {
            buttonShortcut = key
            shortcut(key, pressed: true)
        }
        switch penStyle {
        case .brush: handleBrush(s)
        case .shaper: handleShaper(s)
        case .eraser: handleEraser(s)
        case .selector: handleSelector(s)
        case .tools: handleTools(s)
        case .typewriter: handleTypewriter(s)
        }
        if s.phase == .up || s.phase == .cancel, let key = buttonShortcut {
            buttonShortcut = nil
            shortcut(key, pressed: false)
        }
        invalidateOverlay()
    }

    private static func buttonShortcutKey(for s: InputSample) -> ShortcutKey? {
        switch s.device {
        case .mouse, .cursor: s.buttons & 2 != 0 ? .mouseSecondaryButton : nil
        case .pen: s.buttons & 2 != 0 ? .stylusPrimaryButton : s.buttons & 4 != 0 ? .stylusSecondaryButton : nil
        case .eraser: nil
        }
    }

    /// Call periodically (e.g. 30 Hz) while the pen is down; drives hold detection and the laser fade without input events.
    public func tick(time: TimeInterval) {
        if var b = brush, config.brush.shapeRecognition {
            var s = b.last
            s.phase = .move
            s.time = time
            if b.hold.feed(s) { recognizeShape(b) } else { brush = b }
        }
        if !laserTrail.isEmpty {
            laserTrail.removeAll { time - $0.time >= LaserPoint.fadeDuration }
            invalidateOverlay()
        }
    }

    var isGestureActive: Bool {
        brush != nil || shaper != nil || eraser.down || selector.selecting != nil || selector.modify != .idle || tools.isActive
    }

    /// Finishes the gesture in progress as if the pen had been lifted (Rnote `PenEvent::Cancel`).
    func cancelGesture() {
        if let b = brush { finishBrush(b) }
        shaper = nil
        if eraser.down { endEraser() }
        eraser.pos = nil
        if selector.selecting != nil { selector.selecting = nil }
        if selector.modify != .idle { endModify() }
        if tools.isActive { endTool(time: 0) }
    }

    // MARK: Keys

    public func handleKey(_ key: KeyEvent) {
        let ctrl = key.ctrl
        if ctrl, key.key == .space {
            shortcut(.keyboardCtrlSpace, pressed: true)
            shortcut(.keyboardCtrlSpace, pressed: false)
            return
        }
        switch key.key {
        case .escape:
            switch penStyle {
            case .typewriter: endText()
            case .selector: deselect()
            case .shaper: shaperKey(.escape)
            default: cancelGesture()
            }
        case .enter:
            if penStyle == .shaper { shaperKey(.enter) }
        case .delete, .backspace:
            if penStyle == .selector { trashSelection() }
        case .tab:
            if penStyle == .shaper, shaper == nil {
                let all = ShapeBuilderType.allCases
                config.shaper.builderType = all[((all.firstIndex(of: config.shaper.builderType) ?? 0) + 1) % all.count]
            } else if penStyle == .selector, selector.selecting == nil {
                let all = SelectorStyle.allCases
                config.selector.style = all[((all.firstIndex(of: config.selector.style) ?? 0) + 1) % all.count]
            }
        case .character(let c) where ctrl && penStyle != .typewriter:
            switch c.lowercased() {
            case "a": selectAll()
            case "d": duplicateSelection()
            default: break
            }
        case .up, .down, .left, .right:
            guard penStyle != .typewriter else { return }
            let d: CGVector = switch key.key { case .up: CGVector(dx: 0, dy: -1); case .down: CGVector(dx: 0, dy: 1); case .left: CGVector(dx: -1, dy: 0); default: CGVector(dx: 1, dy: 0) }
            if penStyle == .selector, !selection.isEmpty {
                let step = key.modifiers.contains(.shift) ? 10.0 : 1.0
                nudgeSelection(CGVector(dx: d.dx * step, dy: d.dy * step))
            } else {
                let f = ctrl ? 1.0 : 0.33
                pan(by: CGVector(dx: d.dx * store.camera.size.width * f, dy: d.dy * store.camera.size.height * f))
            }
        default: break
        }
    }

    // MARK: History

    func snapshot() -> HistoryEntry { HistoryEntry(strokes: store.strokes, chrono: store.chrono, chronoCounter: store.chronoCounter) }

    /// Pushes the current content as a new history entry (drops the redo tail) and calls `onRecord`.
    func record() {
        history.removeSubrange((historyIndex + 1)...)
        history.append(snapshot())
        if history.count > Self.historyMaxLength { history.removeFirst(history.count - Self.historyMaxLength) }
        historyIndex = history.count - 1
        updateHistoryFlags()
        onRecord?()
    }

    private func updateHistoryFlags() {
        canUndo = historyIndex > 0
        canRedo = historyIndex + 1 < history.count
    }

    public func undo() { step(-1) }
    public func redo() { step(1) }

    private func step(_ d: Int) {
        cancelGesture()
        endText()
        guard history.indices.contains(historyIndex + d) else { return }
        historyIndex += d
        let h = history[historyIndex]
        store.strokes = h.strokes
        store.chrono = h.chrono
        store.chronoCounter = h.chronoCounter
        clearSelection()
        boundsCache.removeAll()
        resizeAutoexpand()
        updateHistoryFlags()
        invalidateAll()
    }

    // MARK: Invalidation

    func markDirty(_ r: CGRect?) {
        guard let r, !r.isNull, !r.isInfinite, r.origin.x.isFinite, r.origin.y.isFinite else { return }
        dirtyRect = dirtyRect.map { $0.union(r) } ?? r
    }

    func invalidateAll() { dirtyAll = true }

    /// Union of the old and new bounds of everything changed since the last call (document coordinates);
    /// `CGRect.infinite` after a load / undo / layout change. Nil when nothing changed.
    public func takeDirtyRect() -> CGRect? {
        defer { dirtyRect = nil; dirtyAll = false }
        return dirtyAll ? .infinite : dirtyRect
    }

    func invalidateOverlay() {
        let b = overlayBounds()
        markDirty(lastOverlayBounds)
        markDirty(b)
        lastOverlayBounds = b
    }

    func emit(_ e: EngineEvent) { onEvent?(e) }
}
