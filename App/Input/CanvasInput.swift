// mnote — GPL-3.0-or-later. NSEvent -> InputSample / KeyEvent, scrolling and zooming.
import AppKit
import MnoteCore
import MnoteEngine

extension CanvasView {
    // MARK: Samples

    private func modifiers(_ f: NSEvent.ModifierFlags) -> Modifiers {
        var m: Modifiers = []
        if f.contains(.shift) { m.insert(.shift) }
        if f.contains(.control) { m.insert(.control) }
        if f.contains(.option) { m.insert(.option) }
        if f.contains(.command) { m.insert(.command) }
        return m
    }

    private func sample(_ e: NSEvent, _ phase: InputSample.Phase, secondary: Bool = false) -> InputSample {
        let pos = docPoint(convert(e.locationInWindow, from: nil))
        var s: InputSample
        if e.subtype == .tabletPoint {
            s = InputSample(phase: phase, pos: pos, pressure: Double(e.pressure), time: e.timestamp, device: tabletDevice)
            s.tilt = CGPoint(x: e.tilt.x, y: e.tilt.y)
            s.rotation = Double(e.rotation)
            s.tangentialPressure = Double(e.tangentialPressure)
            s.buttons = Int(e.buttonMask.rawValue)
            if secondary, s.buttons & 6 == 0 { s.buttons |= 2 }
        } else if inTabletProximity, let t = lastTabletEvent {
            // Some drivers deliver the pen data in separate tablet-point events.
            s = InputSample(phase: phase, pos: pos, pressure: Double(t.pressure), time: e.timestamp, device: tabletDevice)
            s.tilt = CGPoint(x: t.tilt.x, y: t.tilt.y)
            s.rotation = Double(t.rotation)
            s.tangentialPressure = Double(t.tangentialPressure)
            s.buttons = secondary ? 2 : 0
        } else {
            s = InputSample(phase: phase, pos: pos, pressure: nil, time: e.timestamp, device: .mouse)
            s.buttons = secondary ? 2 : 0
        }
        s.modifiers = modifiers(e.modifierFlags)
        return s
    }

    private func feed(_ e: NSEvent, _ phase: InputSample.Phase, secondary: Bool = false) {
        engine.handle(sample(e, phase, secondary: secondary))
        sync()
    }

    // MARK: Pointer

    private func begin(_ e: NSEvent, secondary: Bool = false) {
        if window?.firstResponder !== self { window?.makeFirstResponder(self) }
        if editor != nil, engine.penStyle != .typewriter { engine.endText() }
        isDown = true
        NSEvent.isMouseCoalescingEnabled = false
        startTimer()
        feed(e, .down, secondary: secondary)
    }

    private func end(_ e: NSEvent, secondary: Bool = false) {
        guard isDown else { return }
        isDown = false
        NSEvent.isMouseCoalescingEnabled = true
        feed(e, .up, secondary: secondary)
        if engine.laserTrail.isEmpty { tickTimer?.invalidate(); tickTimer = nil }
    }

    override func mouseDown(with e: NSEvent) { begin(e) }
    override func mouseDragged(with e: NSEvent) { if isDown { feed(e, .move) } }
    override func mouseUp(with e: NSEvent) { end(e) }
    override func rightMouseDown(with e: NSEvent) { begin(e, secondary: true) }
    override func rightMouseDragged(with e: NSEvent) { if isDown { feed(e, .move, secondary: true) } }
    override func rightMouseUp(with e: NSEvent) { end(e, secondary: true) }

    override func otherMouseDown(with e: NSEvent) {
        if e.buttonNumber == 2 { panning = true; NSCursor.closedHand.push() } else { begin(e) }
    }

    override func otherMouseDragged(with e: NSEvent) {
        if panning { engine.pan(by: CGVector(dx: -e.deltaX, dy: -e.deltaY)); sync() } else if isDown { feed(e, .move) }
    }

    override func otherMouseUp(with e: NSEvent) {
        if panning { panning = false; NSCursor.pop() } else { end(e) }
    }

    override func mouseMoved(with e: NSEvent) {
        guard !isDown else { return }
        feed(e, .proximity)
    }

    // MARK: Tablet

    override func tabletProximity(with e: NSEvent) {
        inTabletProximity = e.isEnteringProximity
        if e.isEnteringProximity {
            tabletDevice = switch e.pointingDeviceType {
            case .eraser: .eraser
            case .cursor: .cursor
            default: .pen
            }
        } else {
            lastTabletEvent = nil
        }
    }

    override func tabletPoint(with e: NSEvent) {
        lastTabletEvent = e
    }

    // MARK: Scroll / zoom

    override func scrollWheel(with e: NSEvent) {
        if e.modifierFlags.contains(.command) || e.modifierFlags.contains(.control) {
            let f = exp(e.scrollingDeltaY * (e.hasPreciseScrollingDeltas ? 0.01 : 0.05))
            zoom(by: f, at: convert(e.locationInWindow, from: nil))
        } else {
            let k = e.hasPreciseScrollingDeltas ? 1.0 : 10.0
            engine.pan(by: CGVector(dx: -e.scrollingDeltaX * k, dy: -e.scrollingDeltaY * k))
            sync()
        }
    }

    override func magnify(with e: NSEvent) {
        guard !UserDefaults.standard.bool(forKey: "blockPinchZoom") else { return }
        zoom(by: 1 + e.magnification, at: convert(e.locationInWindow, from: nil))
    }

    override func smartMagnify(with e: NSEvent) {
        let f = engine.store.document.config.format
        let fit = bounds.width / (f.width + 2 * 12.0)
        let target = abs(engine.camera.zoom - fit) < 0.01 ? 1.0 : fit
        engine.setZoom(target, anchor: CGPoint(x: bounds.width / 2, y: 0))
        engine.returnToOrigin(viewWidth: bounds.width)
        sync()
    }

    func zoom(by factor: Double, at anchor: CGPoint) {
        engine.setZoom(engine.camera.zoom * factor, anchor: anchor)
        sync()
    }

    // MARK: Keyboard

    override func keyDown(with e: NSEvent) {
        let key: KeyEvent.Key
        switch e.keyCode {
        case 53: key = .escape
        case 36, 76: key = .enter
        case 117: key = .delete
        case 51: key = .backspace
        case 48: key = .tab
        case 49: key = .space
        case 126: key = .up
        case 125: key = .down
        case 123: key = .left
        case 124: key = .right
        default:
            guard let c = e.charactersIgnoringModifiers?.first else { return super.keyDown(with: e) }
            key = .character(c)
        }
        engine.handleKey(KeyEvent(key, modifiers: modifiers(e.modifierFlags)))
        sync()
    }

    override func flagsChanged(with e: NSEvent) {
        // Modifiers are read from each event; nothing to track.
        super.flagsChanged(with: e)
    }
}
