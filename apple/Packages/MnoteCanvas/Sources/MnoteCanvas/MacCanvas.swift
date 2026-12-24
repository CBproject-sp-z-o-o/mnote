#if os(macOS)
    import AppKit
    import Metal
    import MnoteEngine
    import QuartzCore

    final class MacCanvas: NSView, CanvasHost {
        private var controller: CanvasController
        private var link: CADisplayLink?
        private var input: PenRecognizer!
        private var proximityMonitor: Any?
        private var hud: NSTextField?
        private var hudTimer: Timer?
        private var lastPresented: Double?
        private var needsRender = true
        /// Display refreshes without anything to draw. The link stays on for a moment: pausing it between
        /// two scroll events drops frames.
        private var idleTicks = 0
        /// The eraser end of the tablet pen is near. A property of the device, shared by all canvases.
        private static var erasing = false
        private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }

        init(controller: CanvasController) {
            self.controller = controller
            super.init(frame: .zero)
            wantsLayer = true
            input = PenRecognizer(canvas: self)
            addGestureRecognizer(input)
            addTrackingArea(
                NSTrackingArea(
                    rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                    owner: self))
            connect()
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func makeBackingLayer() -> CALayer {
            let layer = CAMetalLayer()
            layer.pixelFormat = CanvasRenderer.colorPixelFormat
            // For a composited window: at 60 Hz input took 2.8 refreshes at p95 with three, 1.5 with two.
            layer.maximumDrawableCount = 2
            // Blending happens on encoded values, the system converts to the display.
            layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
            layer.isOpaque = true
            layer.framebufferOnly = true
            return layer
        }

        override var isFlipped: Bool { true }
        override var acceptsFirstResponder: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { false }

        var owner: CanvasController { controller }

        func attach(_ next: CanvasController) {
            guard next !== controller else { return }
            release()
            controller = next
            connect()
        }

        private func connect() {
            metalLayer.device = controller.renderer.device
            controller.host = self
            controller.onOptionsChange = { [weak self] in self?.updateHUD() }
            updateSize()
            updateBackground()
            updateHUD()
            setNeedsRender()
        }

        /// Give up the controller, unless a newer view has taken it over already.
        private func release() {
            input.abort()
            guard controller.host === self else { return }
            controller.endInput()
            controller.host = nil
            controller.onOptionsChange = nil
        }

        func detach() {
            release()
            NotificationCenter.default.removeObserver(self)
            link?.invalidate()
            link = nil
            hudTimer?.invalidate()
            hudTimer = nil
            if let proximityMonitor { NSEvent.removeMonitor(proximityMonitor) }
            proximityMonitor = nil
        }

        // MARK: display

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else {
                detach()
                return
            }
            // Again after a removal: the controller forgot the view.
            connect()
            observeInterruptions()
            if link == nil {
                // The view's display link, not CAMetalDisplayLink: measured at 60 Hz, that one aims three
                // refreshes ahead whatever latency is asked for.
                let link = displayLink(target: self, selector: #selector(frame(_:)))
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
                link.add(to: .main, forMode: .common)
                self.link = link
            }
            if proximityMonitor == nil {
                proximityMonitor = NSEvent.addLocalMonitorForEvents(matching: .tabletProximity) { [weak self] event in
                    self?.proximity(event)
                    return event
                }
            }
            setNeedsRender()
        }

        override func layout() {
            super.layout()
            updateSize()
        }

        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            updateSize()
        }

        private func updateSize() {
            let scale = window?.backingScaleFactor ?? 2
            guard bounds.width > 0, bounds.height > 0 else { return }
            metalLayer.contentsScale = scale
            metalLayer.drawableSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
            controller.resize([bounds.width, bounds.height], scale: scale)
            setNeedsRender()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            updateBackground()
        }

        private func updateBackground() {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                if let c = NSColor.underPageBackgroundColor.usingColorSpace(.sRGB) {
                    controller.renderer.backgroundColor = [c.redComponent, c.greenComponent, c.blueComponent, 1]
                }
            }
            setNeedsRender()
        }

        func setNeedsRender() {
            needsRender = true
            link?.isPaused = false
        }

        // MARK: interruptions

        /// The release of a button may never arrive after any of these.
        private func observeInterruptions() {
            let center = NotificationCenter.default
            center.removeObserver(self)
            for name in [
                NSWindow.didResignKeyNotification, NSWindow.willBeginSheetNotification, NSWindow.willCloseNotification,
            ] {
                center.addObserver(self, selector: #selector(interrupted), name: name, object: window)
            }
            center.addObserver(
                self, selector: #selector(interrupted), name: NSApplication.didResignActiveNotification, object: nil)
        }

        @objc private func interrupted() {
            input.abort()
            controller.endInput()
        }

        // MARK: overlay

        private func updateHUD() {
            if controller.showsDebugOverlay, hud == nil {
                let label = NSTextField(labelWithString: "")
                label.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
                label.textColor = .white
                label.backgroundColor = .black.withAlphaComponent(0.7)
                label.drawsBackground = true
                label.maximumNumberOfLines = 0
                label.frame = NSRect(x: 8, y: 8, width: 520, height: 80)
                addSubview(label)
                hud = label
                hudTimer = .scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.hud?.stringValue = self.controller.statistics.summary
                    }
                }
            } else if !controller.showsDebugOverlay {
                hud?.removeFromSuperview()
                hud = nil
                hudTimer?.invalidate()
                hudTimer = nil
            }
        }

        // MARK: pointer

        /// Which end of the pen is near is not filtered by window: the pen is one device, and leaving over
        /// another window must not leave the eraser on. Ending the preview only does something in the
        /// view which shows one.
        private func proximity(_ event: NSEvent) {
            Self.erasing = event.isEnteringProximity && event.pointingDeviceType == .eraser
            if !event.isEnteringProximity { controller.endHover() }
        }

        override func tabletProximity(with event: NSEvent) { proximity(event) }

        override func mouseMoved(with event: NSEvent) { hover(event) }

        override func mouseExited(with event: NSEvent) { controller.endHover() }

        private func hover(_ event: NSEvent) {
            guard !controller.isPenDown else { return }
            controller.input([sample(event, phase: MnotePenPhase_Hover)])
        }

        func sample(_ event: NSEvent, phase: MnotePenPhase) -> MnotePenSample {
            let at = convert(event.locationInWindow, from: nil)
            let tablet = event.subtype == .tabletPoint
            let flags = event.modifierFlags
            var modifiers: UInt8 = 0
            if flags.contains(.shift) { modifiers |= 1 }
            if flags.contains(.control) || flags.contains(.command) { modifiers |= 2 }
            if flags.contains(.option) { modifiers |= 4 }
            // The trackpad and the mouse draw as a mouse.
            let tool = tablet ? (Self.erasing ? MnoteTool_Eraser : MnoteTool_Pen) : MnoteTool_Mouse
            return MnotePenSample(
                time: event.timestamp, x: at.x, y: at.y, pressure: tablet ? Double(event.pressure) : 0.5,
                tiltX: tablet ? event.tilt.x : 0, tiltY: tablet ? -event.tilt.y : 0, phase: phase, tool: tool,
                modifiers: modifiers)
        }

        // MARK: scroll and zoom

        override func scrollWheel(with event: NSEvent) {
            controller.stopInertia()
            let precise = event.hasPreciseScrollingDeltas
            if !event.modifierFlags.intersection([.command, .control]).isEmpty {
                let delta = event.scrollingDeltaY
                guard delta != 0 else { return }
                let factor = precise ? exp(delta * 0.01) : delta > 0 ? 1.1 : 1 / 1.1
                controller.setZoom(controller.camera.zoom * factor, anchor: convert(event.locationInWindow, from: nil))
                return
            }
            // Momentum events of the trackpad come with the same method.
            let step = precise ? 1.0 : 12.0
            controller.scroll(by: [-event.scrollingDeltaX * step, -event.scrollingDeltaY * step])
        }

        override func magnify(with event: NSEvent) {
            guard !controller.blocksPinchZoom else { return }
            controller.setZoom(
                controller.camera.zoom * (1 + event.magnification), anchor: convert(event.locationInWindow, from: nil))
        }
    }

    extension MacCanvas {
        @objc private func frame(_ link: CADisplayLink) {
            guard needsRender else {
                idleTicks += 1
                if idleTicks > 30 {
                    link.isPaused = true
                    lastPresented = nil
                }
                return
            }
            needsRender = false
            idleTicks = 0
            // A composited window cannot tear, and waiting for the vertical sync in addition to the
            // compositor costs a whole frame. Full screen may be scanned out directly: sync there.
            let sync = window?.styleMask.contains(.fullScreen) == true
            if metalLayer.displaySyncEnabled != sync { metalLayer.displaySyncEnabled = sync }
            // With the sync, two drawables are both taken until a refresh: the main thread waited in
            // `nextDrawable` for one or two of them. Without it, a third only queues a frame more.
            let drawables = sync ? 3 : 2
            if metalLayer.maximumDrawableCount != drawables { metalLayer.maximumDrawableCount = drawables }
            controller.setDisplayRefresh(1 / Double(window?.screen?.maximumFramesPerSecond ?? 60))
            var drawable: (any CAMetalDrawable)?
            let result = controller.render(
                into: { [metalLayer] in
                    drawable = metalLayer.nextDrawable()
                    return drawable?.texture
                }, targetTime: link.targetTimestamp)
            if let commandBuffer = result.commandBuffer, let drawable {
                let state = signposter.beginInterval("present")
                let times = result.sampleTimes
                drawable.addPresentedHandler { @Sendable [weak self] drawable in
                    let time = drawable.presentedTime
                    Task { @MainActor in self?.presented(at: time, sampleTimes: times) }
                }
                commandBuffer.present(drawable)
                commandBuffer.commit()
                signposter.endInterval("present", state)
            }
            if result.needsMore { needsRender = true }
        }

        private func presented(at time: Double, sampleTimes: [Double]) {
            controller.presented(at: time, previous: lastPresented, sampleTimes: sampleTimes)
            lastPresented = link?.isPaused == false ? time : nil
        }
    }

    /// Mouse and tablet through a gesture recognizer, which also receives Sidecar input (TN3212).
    final class PenRecognizer: NSGestureRecognizer {
        private enum Mode { case draw, pan }
        private weak var canvas: MacCanvas?
        private var mode: Mode?
        /// The button which began the stroke or the pan, only its release ends it.
        private var button = 0
        private var last: NSPoint = .zero
        private var coalescing: Bool?

        init(canvas: MacCanvas) {
            self.canvas = canvas
            super.init(target: nil, action: nil)
            if #available(macOS 27.0, *) { isCancellableByScrollGesture = false }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func location(in view: NSView?) -> NSPoint {
            guard let canvas else { return .zero }
            return canvas.convert(last, to: view)
        }

        private func begin(_ event: NSEvent, button: Int) {
            guard let canvas else { return }
            if mode != nil {
                // Another button while one is held does nothing. The primary one cannot be pressed twice:
                // its release, or that of the other, got lost.
                guard button == 0 else { return }
                canvas.owner.endInput()
                restore()
                mode = nil
            }
            let tablet = event.subtype == .tabletPoint
            // A barrel button pressed while the pen hovers is a shortcut, not a stroke.
            if tablet && button != 0 && event.pressure <= 0 {
                canvas.owner.onShortcut?(button == 1 ? .stylusPrimaryButton : .stylusSecondaryButton)
                return
            }
            self.button = button
            last = canvas.convert(event.locationInWindow, from: nil)
            canvas.window?.makeFirstResponder(canvas)
            canvas.owner.stopInertia()
            // Middle drag and option drag move the view.
            if !tablet && (button == 2 || event.modifierFlags.contains(.option)) {
                mode = .pan
                canvas.owner.isGesturing = true
                recognized()
                return
            }
            if button == 1 {
                canvas.owner.onShortcut?(tablet ? .stylusPrimaryButton : .mouseSecondaryButton)
            } else if button == 2 {
                canvas.owner.onShortcut?(.stylusSecondaryButton)
            }
            mode = .draw
            // Every tablet report counts while drawing.
            coalescing = NSEvent.isMouseCoalescingEnabled
            NSEvent.isMouseCoalescingEnabled = false
            canvas.owner.input([canvas.sample(event, phase: MnotePenPhase_Down)])
            recognized()
        }

        private func recognized() {
            state = state == .possible ? .began : .changed
        }

        /// End whatever is going on, from outside of event handling.
        func abort() {
            guard mode != nil else { return }
            if mode == .draw { canvas?.owner.endInput() }
            mode = nil
            restore()
            isEnabled = false
            isEnabled = true
        }

        private func move(_ event: NSEvent, button: Int) {
            guard let canvas, let mode, button == self.button else { return }
            let at = canvas.convert(event.locationInWindow, from: nil)
            if mode == .pan {
                canvas.owner.scroll(by: [last.x - at.x, last.y - at.y])
            } else {
                canvas.owner.input([canvas.sample(event, phase: MnotePenPhase_Move)])
            }
            last = at
            state = .changed
        }

        private func finish(_ event: NSEvent?, button: Int? = nil, cancelled: Bool = false) {
            guard let canvas, let mode, button == nil || button == self.button else { return }
            if mode == .draw {
                if let event, !cancelled {
                    canvas.owner.input([canvas.sample(event, phase: MnotePenPhase_Up)])
                } else {
                    canvas.owner.endInput()
                }
            }
            self.mode = nil
            restore()
            state = cancelled ? .cancelled : .ended
        }

        private func restore() {
            canvas?.owner.isGesturing = false
            if let coalescing { NSEvent.isMouseCoalescingEnabled = coalescing }
            coalescing = nil
        }

        override func reset() {
            if mode == .draw { canvas?.owner.endInput() }
            mode = nil
            restore()
            super.reset()
        }

        override func mouseDown(with event: NSEvent) { begin(event, button: 0) }
        override func rightMouseDown(with event: NSEvent) { begin(event, button: 1) }
        override func otherMouseDown(with event: NSEvent) { begin(event, button: 2) }
        override func mouseDragged(with event: NSEvent) { move(event, button: 0) }
        override func rightMouseDragged(with event: NSEvent) { move(event, button: 1) }
        override func otherMouseDragged(with event: NSEvent) { move(event, button: 2) }
        override func mouseUp(with event: NSEvent) { finish(event, button: 0) }
        override func rightMouseUp(with event: NSEvent) { finish(event, button: 1) }
        override func otherMouseUp(with event: NSEvent) { finish(event, button: 2) }
        override func mouseCancelled(with event: NSEvent) { finish(nil, cancelled: true) }
    }
#endif
