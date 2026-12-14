// mnote — GPL-3.0-or-later. UITouch -> InputSample, finger scroll/zoom, Pencil interactions and hover, hardware keys.
import UIKit
import MnoteCore
import MnoteEngine

extension CanvasView {
    private var drawWithFinger: Bool { UserDefaults.standard.bool(forKey: "drawWithFinger") }

    func installInput() {
        // Fingers scroll (one or two) and zoom; with "draw with a finger" on, one finger draws so scrolling needs two.
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned))
        pan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        pan.allowedScrollTypesMask = .all // mouse wheel and trackpad scrolling
        pan.maximumNumberOfTouches = 2
        pan.delegate = self
        addGestureRecognizer(pan)
        self.pan = pan
        updatePanTouches()
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched))
        pinch.delegate = self
        addGestureRecognizer(pinch)
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(hovered))
        addGestureRecognizer(hover)
        // Pencil double-tap / squeeze.
        addInteraction(UIPencilInteraction(delegate: self))
        // The canvas is not a text field; this keeps system Scribble from turning Pencil strokes into text handwriting here.
        addInteraction(UIScribbleInteraction(delegate: self))
        NotificationCenter.default.addObserver(self, selector: #selector(defaultsChanged), name: UserDefaults.didChangeNotification, object: nil)
    }

    @objc private func defaultsChanged() { updatePanTouches() }

    private func updatePanTouches() { pan?.minimumNumberOfTouches = drawWithFinger ? 2 : 1 }

    // MARK: Samples

    private func sample(_ t: UITouch, _ phase: InputSample.Phase, event: UIEvent?) -> InputSample {
        let pos = docPoint(t.preciseLocation(in: self))
        var s: InputSample
        switch t.type {
        case .pencil:
            let maxForce = t.maximumPossibleForce
            s = InputSample(phase: phase, pos: pos, pressure: maxForce > 0 ? Double(min(t.force / maxForce, 1)) : nil, time: t.timestamp, device: .pen)
            // NSEvent-style tilt: direction of the lean, magnitude 0 (upright) ... 1 (flat).
            let lean = (Double.pi / 2 - Double(t.altitudeAngle)) / (Double.pi / 2)
            let azimuth = Double(t.azimuthAngle(in: self))
            s.tilt = CGPoint(x: cos(azimuth) * lean, y: sin(azimuth) * lean)
            s.rotation = Double(t.rollAngle) * 180 / .pi // Pencil Pro barrel roll
        case .indirectPointer:
            s = InputSample(phase: phase, pos: pos, pressure: nil, time: t.timestamp, device: .mouse)
            if event?.buttonMask.contains(.secondary) == true { s.buttons = 2 }
        default:
            s = InputSample(phase: phase, pos: pos, pressure: nil, time: t.timestamp, device: .pen)
        }
        if let m = event?.modifierFlags {
            if m.contains(.shift) { s.modifiers.insert(.shift) }
            if m.contains(.control) { s.modifiers.insert(.control) }
            if m.contains(.alternate) { s.modifiers.insert(.option) }
            if m.contains(.command) { s.modifiers.insert(.command) }
        }
        return s
    }

    private func draws(_ t: UITouch) -> Bool {
        t.type == .pencil || t.type == .indirectPointer || (t.type == .direct && drawWithFinger)
    }

    // MARK: Touches

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        hoverRing.isHidden = true
        if isDown {
            // A second finger means scroll/zoom: abandon a finger stroke. A Pencil stroke keeps going.
            if activeTouch?.type == .direct, touches.contains(where: { $0.type == .direct }) { cancelStroke() }
            return
        }
        guard let t = touches.first(where: draws) else { return }
        if editor != nil, engine.penStyle != .typewriter { engine.endText() }
        activeTouch = t
        isDown = true
        startTimer()
        engine.handle(sample(t, .down, event: event))
        sync()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard isDown, let t = activeTouch, touches.contains(t) else { return }
        // Coalesced touches carry every sample the digitizer produced since the last frame (Pencil samples at 240 Hz).
        for c in event?.coalescedTouches(for: t) ?? [t] { engine.handle(sample(c, .move, event: event)) }
        sync()
        // Predicted touches are not fed: the engine's stroke modeler already extrapolates the live end of the stroke.
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard isDown, let t = activeTouch, touches.contains(t) else { return }
        engine.handle(sample(t, .up, event: event))
        finishStroke()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard isDown, let t = activeTouch, touches.contains(t) else { return }
        cancelStroke(event: event)
    }

    private func cancelStroke(event: UIEvent? = nil) {
        guard let t = activeTouch else { return }
        engine.handle(sample(t, .cancel, event: event))
        finishStroke()
    }

    private func finishStroke() {
        isDown = false
        activeTouch = nil
        if engine.laserTrail.isEmpty { tickTimer?.invalidate(); tickTimer = nil }
        sync()
    }

    // MARK: Finger scroll / zoom

    @objc private func panned(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: self)
        g.setTranslation(.zero, in: self)
        engine.pan(by: CGVector(dx: -t.x, dy: -t.y))
        sync()
    }

    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        guard !UserDefaults.standard.bool(forKey: "blockPinchZoom") else { return }
        let f = g.scale
        g.scale = 1
        engine.setZoom(engine.camera.zoom * f, anchor: g.location(in: self))
        sync()
    }

    // MARK: Hover (Apple Pencil on supported iPads, or a pointer)

    @objc private func hovered(_ g: UIHoverGestureRecognizer) {
        guard !isDown, g.state == .began || g.state == .changed else { return hoverRing.isHidden = true }
        let p = g.location(in: self)
        engine.handle(InputSample(phase: .proximity, pos: docPoint(p), pressure: nil, time: ProcessInfo.processInfo.systemUptime, device: .pen))
        sync()
        // Brush-size cursor.
        let showRing = (UserDefaults.standard.object(forKey: "drawingCursor") as? Bool ?? true) && [.brush, .shaper].contains(engine.penStyle)
        hoverRing.isHidden = !showRing
        guard showRing else { return }
        let d = max(engine.penWidth * engine.camera.zoom, 4)
        hoverRing.path = CGPath(ellipseIn: CGRect(x: -d / 2, y: -d / 2, width: d, height: d), transform: nil)
        hoverRing.position = p
    }

    // MARK: Hardware keyboard

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var unhandled = presses
        for press in presses {
            guard let key = press.key, let k = keyEvent(key) else { continue }
            engine.handleKey(k)
            sync()
            unhandled.remove(press)
        }
        if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
    }

    private func keyEvent(_ key: UIKey) -> KeyEvent? {
        var m: Modifiers = []
        if key.modifierFlags.contains(.shift) { m.insert(.shift) }
        if key.modifierFlags.contains(.control) { m.insert(.control) }
        if key.modifierFlags.contains(.alternate) { m.insert(.option) }
        if key.modifierFlags.contains(.command) { m.insert(.command) }
        let k: KeyEvent.Key
        switch key.keyCode {
        case .keyboardEscape: k = .escape
        case .keyboardReturnOrEnter, .keypadEnter: k = .enter
        case .keyboardDeleteForward: k = .delete
        case .keyboardDeleteOrBackspace: k = .backspace
        case .keyboardTab: k = .tab
        case .keyboardSpacebar: k = .space
        case .keyboardUpArrow: k = .up
        case .keyboardDownArrow: k = .down
        case .keyboardLeftArrow: k = .left
        case .keyboardRightArrow: k = .right
        default:
            guard let c = key.charactersIgnoringModifiers.first else { return nil }
            k = .character(c)
        }
        return KeyEvent(k, modifiers: m)
    }
}

extension CanvasView: UIGestureRecognizerDelegate {
    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool { !isDown || activeTouch?.type == .direct }
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}

// MARK: Apple Pencil double-tap and squeeze

extension CanvasView: UIPencilInteractionDelegate {
    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
        runPencilAction(UIPencilInteraction.preferredTapAction)
    }

    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
        if squeeze.phase == .ended { runPencilAction(UIPencilInteraction.preferredSqueezeAction) }
    }

    /// Honours the action the user chose in Settings > Apple Pencil.
    private func runPencilAction(_ action: UIPencilPreferredAction) {
        switch action {
        case .switchEraser: switchTool(to: .eraser)
        case .switchPrevious: switchTool(to: previousPenStyle ?? .brush)
        case .showColorPalette, .showInkAttributes, .showContextualPalette:
            NotificationCenter.default.post(name: .mnoteShowInspector, object: nil)
        default: break
        }
    }

    /// Switches to `style`, or back to the pen that was active before when it is already the current one.
    private func switchTool(to style: PenStyle) {
        let current = engine.penStyle
        if current == style, let back = previousPenStyle, back != style {
            previousPenStyle = current
            engine.selectPen(back)
        } else if current != style {
            previousPenStyle = current
            engine.selectPen(style)
        }
        sync()
    }
}

// MARK: Scribble

extension CanvasView: UIScribbleInteractionDelegate {
    func scribbleInteraction(_ interaction: UIScribbleInteraction, shouldBeginAt location: CGPoint) -> Bool { false }
}
