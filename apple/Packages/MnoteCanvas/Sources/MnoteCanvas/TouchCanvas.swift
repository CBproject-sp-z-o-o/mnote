#if os(iOS)
    import Metal
    import MnoteEngine
    import QuartzCore
    import UIKit

    final class TouchCanvas: UIView, CanvasHost, UIGestureRecognizerDelegate, UIPencilInteractionDelegate {
        private var controller: CanvasController
        private var link: UIUpdateLink!
        private var needsRender = false
        private var idleTicks = 0
        private var pan: UIPanGestureRecognizer!
        private var pinch: UIPinchGestureRecognizer!
        private var hover: UIHoverGestureRecognizer!
        /// The touch which draws.
        private var stroke: UITouch?
        private var fingers: Set<UITouch> = []
        /// Set by a second finger, until all are lifted.
        private var fingersBusy = false
        private var hoverTime: Double?
        private var lastPan = CGPoint.zero
        private var lastPinch: CGFloat = 1
        private var lastPresented: Double?
        private var hud: UILabel?
        private var hudTimer: Timer?
        /// Late pencil values the engine interface cannot take.
        private(set) var ignoredEstimationUpdates = 0

        override class var layerClass: AnyClass { CAMetalLayer.self }
        private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }

        init(controller: CanvasController) {
            self.controller = controller
            super.init(frame: .zero)
            isMultipleTouchEnabled = true
            metalLayer.pixelFormat = CanvasRenderer.colorPixelFormat
            metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
            metalLayer.isOpaque = true
            metalLayer.framebufferOnly = true

            pan = UIPanGestureRecognizer(target: self, action: #selector(panned))
            pan.allowedScrollTypesMask = .all
            pan.maximumNumberOfTouches = 2
            pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched))
            hover = UIHoverGestureRecognizer(target: self, action: #selector(hovered))
            for recognizer in [pan, pinch, hover] as [UIGestureRecognizer] {
                recognizer.delegate = self
                recognizer.cancelsTouchesInView = false
                recognizer.delaysTouchesEnded = false
                addGestureRecognizer(recognizer)
            }
            addInteraction(UIPencilInteraction(delegate: self))

            link = UIUpdateLink(view: self)
            link.wantsLowLatencyEventDispatch = true
            link.wantsImmediatePresentation = true
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
            for phase in [UIUpdateActionPhase.beforeCATransactionCommit, .beforeLowLatencyCATransactionCommit] {
                link.addAction(to: phase) { [weak self] _, info in self?.frame(info) }
            }
            link.isEnabled = false

            NotificationCenter.default.addObserver(
                self, selector: #selector(resigned), name: UIApplication.willResignActiveNotification, object: nil)
            registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitDisplayScale.self]) {
                (view: TouchCanvas, _: UITraitCollection) in view.traitsChanged()
            }
            connect()
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        func attach(_ next: CanvasController) {
            guard next !== controller else { return }
            release()
            controller = next
            connect()
        }

        private func connect() {
            metalLayer.device = controller.renderer.device
            controller.host = self
            controller.onOptionsChange = { [weak self] in self?.optionsChanged() }
            updateSize()
            traitsChanged()
            optionsChanged()
            setNeedsRender()
        }

        /// Give up the controller, unless a newer view has taken it over already.
        private func release() {
            stroke = nil
            guard controller.host === self else { return }
            controller.endInput()
            controller.host = nil
            controller.onOptionsChange = nil
        }

        func detach() {
            release()
            link.isEnabled = false
            hudTimer?.invalidate()
            hudTimer = nil
        }

        private func optionsChanged() {
            pan.minimumNumberOfTouches = controller.drawWithTouch ? 2 : 1
            updateHUD()
        }

        /// The app or the scene is going away: what was drawn is kept.
        @objc private func resigned() {
            stroke = nil
            fingers = []
            fingersBusy = false
            controller.endInput()
        }

        // MARK: display

        override func didMoveToWindow() {
            super.didMoveToWindow()
            let center = NotificationCenter.default
            let sceneEvents = [UIScene.willDeactivateNotification, UIScene.didEnterBackgroundNotification]
            for name in sceneEvents { center.removeObserver(self, name: name, object: nil) }
            if let window {
                // One scene of several can go inactive on its own.
                for name in sceneEvents {
                    center.addObserver(self, selector: #selector(resigned), name: name, object: window.windowScene)
                }
                // Again after a removal: the controller forgot the view.
                connect()
            } else {
                detach()
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            updateSize()
        }

        private func updateSize() {
            let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : 2
            guard bounds.width > 0, bounds.height > 0 else { return }
            metalLayer.contentsScale = scale
            metalLayer.drawableSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
            controller.resize([bounds.width, bounds.height], scale: scale)
            setNeedsRender()
        }

        private func traitsChanged() {
            var (r, g, b, a) = (CGFloat.zero, CGFloat.zero, CGFloat.zero, CGFloat.zero)
            UIColor.secondarySystemBackground.resolvedColor(with: traitCollection).getRed(&r, green: &g, blue: &b, alpha: &a)
            controller.renderer.backgroundColor = [r, g, b, 1]
            updateSize()
            setNeedsRender()
        }

        func setNeedsRender() {
            needsRender = true
            link.isEnabled = true
            link.requiresContinuousUpdates = true
        }

        private func frame(_ info: UIUpdateInfo) {
            guard needsRender, metalLayer.drawableSize.width > 0 else {
                // Stays on for a moment: switching it off between two scroll events drops frames.
                idleTicks += 1
                if idleTicks > 30 {
                    link.requiresContinuousUpdates = false
                    link.isEnabled = false
                    lastPresented = nil
                }
                return
            }
            needsRender = false
            idleTicks = 0
            controller.setDisplayRefresh(1 / Double(window?.screen.maximumFramesPerSecond ?? 60))
            var drawable: (any CAMetalDrawable)?
            let result = controller.render(
                into: { [metalLayer] in
                    drawable = metalLayer.nextDrawable()
                    return drawable?.texture
                }, targetTime: info.estimatedPresentationTime)
            if let commandBuffer = result.commandBuffer, let drawable {
                let state = signposter.beginInterval("present")
                // The simulator cannot say when a drawable was shown.
                #if !targetEnvironment(simulator)
                let times = result.sampleTimes
                drawable.addPresentedHandler { @Sendable [weak self] drawable in
                    let time = drawable.presentedTime
                    Task { @MainActor in self?.presented(at: time, sampleTimes: times) }
                }
                #endif
                commandBuffer.present(drawable)
                commandBuffer.commit()
                signposter.endInterval("present", state)
            }
            if result.needsMore { needsRender = true }
        }

        private func presented(at time: Double, sampleTimes: [Double]) {
            controller.presented(at: time, previous: lastPresented, sampleTimes: sampleTimes)
            lastPresented = link.isEnabled ? time : nil
        }

        private func updateHUD() {
            if controller.showsDebugOverlay, hud == nil {
                let label = UILabel(frame: CGRect(x: 8, y: 40, width: 560, height: 90))
                label.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
                label.textColor = .white
                label.backgroundColor = .black.withAlphaComponent(0.7)
                label.numberOfLines = 0
                addSubview(label)
                hud = label
                hudTimer = .scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.hud?.text = self.controller.statistics.summary
                    }
                }
            } else if !controller.showsDebugOverlay {
                hud?.removeFromSuperview()
                hud = nil
                hudTimer?.invalidate()
                hudTimer = nil
            }
        }

        // MARK: drawing

        private var pencilDown: Bool { stroke?.type == .pencil }

        private func sample(_ touch: UITouch, event: UIEvent?, phase: MnotePenPhase) -> MnotePenSample {
            let at = touch.preciseLocation(in: self)
            var pressure = 0.5
            var tilt = SIMD2<Double>.zero
            var tool = MnoteTool_Touch
            switch touch.type {
            case .pencil:
                tool = MnoteTool_Pen
                if touch.maximumPossibleForce > 0 { pressure = Double(touch.force / touch.maximumPossibleForce) }
                let azimuth = Double(touch.azimuthAngle(in: self))
                let lean = cos(Double(touch.altitudeAngle))
                tilt = [cos(azimuth) * lean, sin(azimuth) * lean]
            case .indirectPointer:
                tool = MnoteTool_Mouse
            default: break
            }
            let flags = event?.modifierFlags ?? []
            var modifiers: UInt8 = 0
            if flags.contains(.shift) { modifiers |= 1 }
            if flags.contains(.control) || flags.contains(.command) { modifiers |= 2 }
            if flags.contains(.alternate) { modifiers |= 4 }
            return MnotePenSample(
                time: touch.timestamp, x: at.x, y: at.y, pressure: pressure, tiltX: tilt.x, tiltY: tilt.y,
                phase: phase, tool: tool, modifiers: modifiers)
        }

        private func samples(_ touch: UITouch, _ event: UIEvent?, last: MnotePenPhase) -> [MnotePenSample] {
            let all = event?.coalescedTouches(for: touch) ?? [touch]
            return all.enumerated().map { i, t in
                sample(t, event: event, phase: i == all.count - 1 ? last : MnotePenPhase_Move)
            }
        }

        private func restartGestures() {
            for recognizer in [pan, pinch] as [UIGestureRecognizer] {
                recognizer.isEnabled = false
                recognizer.isEnabled = true
            }
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            controller.stopInertia()
            for touch in touches {
                if touch.type == .direct {
                    fingers.insert(touch)
                    // A palm resting beside the pencil.
                    if pencilDown { continue }
                    if fingers.count > 1 {
                        fingersBusy = true
                        if stroke?.type == .direct {
                            stroke = nil
                            controller.giveUpFingerStroke(.secondFinger)
                        }
                        continue
                    }
                    if !controller.drawWithTouch || fingersBusy || stroke != nil { continue }
                } else if touch.type == .pencil {
                    if stroke?.type == .direct {
                        controller.giveUpFingerStroke(.pencil)
                    } else if stroke != nil {
                        controller.endInput()
                    }
                    restartGestures()
                } else if touch.type == .indirectPointer {
                    // Alternate drag moves the view, the pan recognizer does that.
                    if event?.modifierFlags.contains(.alternate) == true || stroke != nil { continue }
                    if event?.buttonMask.contains(.secondary) == true { controller.onShortcut?(.mouseSecondaryButton) }
                } else {
                    continue
                }
                stroke = touch
                controller.input([sample(touch, event: event, phase: MnotePenPhase_Down)])
            }
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let stroke, touches.contains(stroke) else { return }
            controller.input(samples(stroke, event, last: MnotePenPhase_Move))
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            if let stroke, touches.contains(stroke) {
                controller.input(samples(stroke, event, last: MnotePenPhase_Up))
                self.stroke = nil
            }
            lifted(touches)
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            if let stroke, touches.contains(stroke) {
                self.stroke = nil
                // System gestures take over fingers. The Pencil and the pointer only get here by
                // interruptions, which keep the ink.
                if stroke.type == .direct {
                    controller.giveUpFingerStroke(.systemGesture)
                } else {
                    controller.endInput()
                }
            }
            lifted(touches)
        }

        private func lifted(_ touches: Set<UITouch>) {
            fingers.subtract(touches)
            if fingers.isEmpty { fingersBusy = false }
        }

        override func touchesEstimatedPropertiesUpdated(_ touches: Set<UITouch>) {
            // Pushed samples cannot be amended, see the README.
            ignoredEstimationUpdates += touches.count
        }

        // MARK: gestures

        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard recognizer !== hover else { return true }
            if touch.type == .pencil || pencilDown { return false }
            // The pointer only pans with the alternate key, else it draws.
            return touch.type != .indirectPointer || recognizer === pinch
        }

        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive event: UIEvent) -> Bool {
            if recognizer === hover { hoverTime = event.timestamp }
            return true
        }

        func gestureRecognizer(
            _ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool { true }

        @objc private func panned(_ recognizer: UIPanGestureRecognizer) {
            switch recognizer.state {
            case .began:
                controller.stopInertia()
                controller.isGesturing = true
                // The translation counts from when a finger landed, which may have drawn a whole stroke
                // since: start from here, or the view jumps by its length.
                lastPan = recognizer.translation(in: self)
                fallthrough
            case .changed:
                let t = recognizer.translation(in: self)
                controller.scroll(by: [lastPan.x - t.x, lastPan.y - t.y])
                lastPan = t
            case .ended:
                controller.isGesturing = false
                let v = recognizer.velocity(in: self)
                controller.fling([-v.x, -v.y])
            default:
                controller.isGesturing = false
            }
        }

        @objc private func pinched(_ recognizer: UIPinchGestureRecognizer) {
            guard !controller.blocksPinchZoom else { return }
            switch recognizer.state {
            case .began:
                lastPinch = 1
                fallthrough
            case .changed:
                let factor = recognizer.scale / lastPinch
                lastPinch = recognizer.scale
                controller.setZoom(controller.camera.zoom * factor, anchor: recognizer.location(in: self))
            default: break
            }
        }

        @objc private func hovered(_ recognizer: UIHoverGestureRecognizer) {
            guard stroke == nil else { return }
            guard recognizer.state == .began || recognizer.state == .changed else {
                // The pencil or pointer left: end the preview.
                controller.endHover()
                return
            }
            let at = recognizer.location(in: self)
            controller.input([
                MnotePenSample(
                    time: hoverTime ?? CanvasClock.now(), x: at.x, y: at.y, phase: MnotePenPhase_Hover,
                    tool: recognizer.zOffset > 0 ? MnoteTool_Pen : MnoteTool_Mouse)
            ])
        }

        // MARK: pencil

        func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
            controller.onPencilDoubleTap?()
        }

        func pencilInteraction(
            _ interaction: UIPencilInteraction, didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze
        ) {
            if squeeze.phase == .ended { controller.onPencilSqueeze?(squeeze.hoverPose?.location) }
        }
    }
#endif
