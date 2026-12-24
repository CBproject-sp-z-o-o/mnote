import Metal
import MnoteEngine
import Testing
@testable import MnoteCanvas

#if os(macOS)
import AppKit

/// A frame of white square images of `side` pixels in a row, 20 units wide, 30 apart.
nonisolated final class ImagesFrame: CanvasFrame, @unchecked Sendable {
    let view: MnoteFrameView
    private let images: UnsafeMutableBufferPointer<MnoteImage>
    private let bytes: UnsafeMutablePointer<UInt8>

    init(seq: UInt64, ids: [UInt64], side: Int = 0, pattern: UInt32 = 0, width: Double = 4000) {
        bytes = .allocate(capacity: max(side * side * 4, 1))
        bytes.initialize(repeating: 0, count: max(side * side * 4, 1))
        for i in stride(from: 3, to: side * side * 4, by: 4) { bytes[i] = 255 }
        images = .allocate(capacity: ids.count)
        for (i, id) in ids.enumerated() {
            var image = MnoteImage()
            image.id = id
            image.group = id
            image.data = UnsafePointer(bytes)
            image.len = side * side * 4
            image.width = UInt32(side)
            image.height = UInt32(side)
            let x = Double(i) * 30
            image.quad = (x, 0, x + 20, 0, x + 20, 20, x, 20)
            images[i] = image
        }
        var v = MnoteFrameView()
        v.seq = seq
        v.page.doc_bounds = MnoteRect(x: 0, y: 0, width: width, height: 4000)
        v.page.background = MnoteColor(r: 1, g: 1, b: 1, a: 1)
        v.page.format_width = 1000
        v.page.format_height = 1000
        v.page.pattern = pattern
        v.page.pattern_width = 32
        v.page.pattern_height = 32
        v.page.pattern_color = MnoteColor(r: 0, g: 0, b: 0, a: 1)
        v.images = UnsafePointer(images.baseAddress)
        v.image_count = images.count
        view = v
    }

    deinit {
        images.deallocate()
        bytes.deallocate()
    }
}

/// A frame with one overlay line.
nonisolated final class OverlayLine: CanvasFrame, @unchecked Sendable {
    let view: MnoteFrameView
    private let items = UnsafeMutableBufferPointer<MnoteOverlayItem>.allocate(capacity: 1)
    private let path = UnsafeMutableBufferPointer<MnotePathElement>.allocate(capacity: 2)

    init(seq: UInt64) {
        var item = MnoteOverlayItem()
        item.kind = MnoteOverlayKind_Stroke.rawValue
        item.color = MnoteColor(r: 0, g: 0, b: 1, a: 0.5)
        item.stroke_width = 4
        item.path_len = 2
        items.initialize(repeating: item)
        var move = MnotePathElement(), line = MnotePathElement()
        move.verb = MnotePathVerb_Move.rawValue
        move.points = (10, 50, 0, 0, 0, 0)
        line.verb = MnotePathVerb_Line.rawValue
        line.points = (190, 50, 0, 0, 0, 0)
        _ = path.initialize(from: [move, line])
        var v = MnoteFrameView()
        v.seq = seq
        v.page.doc_bounds = MnoteRect(x: 0, y: 0, width: 4000, height: 4000)
        v.page.background = MnoteColor(r: 1, g: 1, b: 1, a: 1)
        v.items = UnsafePointer(items.baseAddress)
        v.item_count = 1
        v.path = UnsafePointer(path.baseAddress)
        v.path_count = 2
        view = v
    }

    deinit {
        items.deallocate()
        path.deallocate()
    }
}

/// Encode until nothing is left to upload and read the picture back (BGRA).
func renderPixels(_ renderer: CanvasRenderer, _ camera: CanvasCamera) throws -> [UInt8] {
    let (w, h) = (Int(camera.size.x * camera.scale), Int(camera.size.y * camera.scale))
    let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
    d.usage = [.renderTarget, .shaderRead]
    d.storageMode = .shared
    let target = try #require(renderer.device.makeTexture(descriptor: d))
    repeat {
        let commands = try #require(renderer.encode(camera: camera, target: target))
        commands.commit()
        commands.waitUntilCompleted()
    } while renderer.hasPendingUploads
    var pixels = [UInt8](repeating: 0, count: w * h * 4)
    target.getBytes(&pixels, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
    return pixels
}

@Suite(.serialized) struct RendererReviewTests {
    /// Item 2: a new frame's uploads must not evict images the same frame shows.
    @Test func visibleImagesSurviveABudgetBelowThem() throws {
        // 600 x 600 is 1.44 MB.
        let renderer = try CanvasRenderer(textureBudget: 3 << 20)
        let camera = CanvasCamera(size: [200, 100], scale: 1)
        renderer.setFrame(ImagesFrame(seq: 1, ids: [1, 2], side: 600), camera: camera)
        _ = try renderPixels(renderer, camera)
        renderer.setFrame(ImagesFrame(seq: 2, ids: [1, 2, 3], side: 600), camera: camera)
        let pixels = try renderPixels(renderer, camera)
        for x in [10, 40, 70] { #expect(pixels[(10 * 200 + x) * 4] == 0, "image at \(x) is missing") }
    }

    /// Item 10: a failed command buffer leaves its uploads undone, they are sent again.
    @Test func failedCommandBufferUploadsAgain() throws {
        let renderer = try CanvasRenderer()
        let camera = CanvasCamera(size: [200, 100], scale: 1)
        renderer.setFrame(ImagesFrame(seq: 1, ids: [1, 2], side: 16), camera: camera)
        _ = try renderPixels(renderer, camera)
        renderer.commandBufferFailed(renderer.lastSubmission)
        _ = try renderPixels(renderer, camera)
        #expect(renderer.lastUploadedImages == 2)
    }

    /// Item 7: after a memory warning only what is on screen stays, and overlay memory goes with the overlay.
    @Test func trimAndOverlayRelease() throws {
        let renderer = try CanvasRenderer()
        let camera = CanvasCamera(size: [200, 100], scale: 1)
        renderer.setFrame(ImagesFrame(seq: 1, ids: [1, 2], side: 600), camera: camera)
        _ = try renderPixels(renderer, camera)
        renderer.setFrame(OverlayLine(seq: 2), camera: camera)
        _ = try renderPixels(renderer, camera)
        let withOverlay = renderer.textureBytes
        // The mask of the line is counted.
        #expect(withOverlay >= 2 * 600 * 600 * 4 + 200 * 100)
        renderer.setFrame(ImagesFrame(seq: 3, ids: []), camera: camera)
        _ = try renderPixels(renderer, camera)
        #expect(renderer.textureBytes == 2 * 600 * 600 * 4)
        renderer.trim()
        #expect(renderer.textureBytes == 0)
    }

    /// Item 9.
    @Test(arguments: [100_000.0, 1_000_000, 4_000_000])
    func patternFarFromTheOrigin(far: Double) throws {
        let renderer = try CanvasRenderer()
        let base = (far / 32).rounded() * 32
        let size = SIMD2<Double>(300, 100)
        let camera = CanvasCamera(offset: [base * 6, 0], zoom: 6, size: size, scale: 2)
        renderer.setFrame(ImagesFrame(seq: 1, ids: [], pattern: 2, width: base + 1000), camera: camera)
        let away = try renderPixels(renderer, camera)
        let home = CanvasCamera(offset: [0, 0], zoom: 6, size: size, scale: 2)
        renderer.setFrame(ImagesFrame(seq: 2, ids: [], pattern: 2), camera: home)
        let near = try renderPixels(renderer, home)
        var differing = 0
        for y in 20..<200 {
            for x in 20..<600 where abs(Int(away[(y * 600 + x) * 4]) - Int(near[(y * 600 + x) * 4])) > 16 {
                differing += 1
            }
        }
        #expect(differing == 0)
    }
}

/// Views and their gesture recognizer, driven with made events.
@Suite(.serialized) struct MacCanvasReviewTests {
    let controller: CanvasController
    let source = FakeSource()
    let window = NSWindow(
        contentRect: NSRect(x: -4000, y: -4000, width: 400, height: 300), styleMask: [.titled, .closable],
        backing: .buffered, defer: true)
    let view: MacCanvas
    let pen: PenRecognizer
    let shortcuts = Shortcuts()

    final class Shortcuts { var keys: [ShortcutKey] = [] }

    init() throws {
        controller = try CanvasController(source: source)
        window.isReleasedWhenClosed = false
        view = MacCanvas(controller: controller)
        view.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        window.contentView!.addSubview(view)
        pen = view.gestureRecognizers.compactMap { $0 as? PenRecognizer }.first!
        controller.onShortcut = { [shortcuts] in shortcuts.keys.append($0) }
    }

    private func event(_ type: NSEvent.EventType) -> NSEvent {
        NSEvent.mouseEvent(
            with: type, location: NSPoint(x: 50, y: 50), modifierFlags: [], timestamp: CanvasClock.now(),
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }

    private func tabletEvent(_ type: CGEventType, button: CGMouseButton, pressure: Double) -> NSEvent {
        let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero, mouseButton: button)!
        e.setIntegerValueField(.mouseEventSubtype, value: 1)
        e.setDoubleValueField(.mouseEventPressure, value: pressure)
        e.setDoubleValueField(.tabletEventPointPressure, value: pressure)
        return NSEvent(cgEvent: e)!
    }

    private var phases: [UInt8] { source.state.withLock { $0.samples.map(\.phase) } }

    /// Item 3.
    @Test func anotherButtonDoesNotEndTheStroke() {
        pen.mouseDown(with: event(.leftMouseDown))
        pen.rightMouseDown(with: event(.rightMouseDown))
        pen.rightMouseDragged(with: event(.rightMouseDragged))
        pen.rightMouseUp(with: event(.rightMouseUp))
        #expect(controller.isPenDown)
        #expect(phases == [PenPhase.down.rawValue])
        pen.mouseUp(with: event(.leftMouseUp))
        #expect(!controller.isPenDown)
    }

    @Test func aLostReleaseDoesNotBlockTheNextStroke() {
        pen.mouseDown(with: event(.leftMouseDown))
        pen.mouseDown(with: event(.leftMouseDown))
        #expect(controller.isPenDown)
        #expect(phases == [PenPhase.down.rawValue, PenPhase.cancel.rawValue, PenPhase.down.rawValue])
        pen.mouseUp(with: event(.leftMouseUp))
        pen.rightMouseDown(with: event(.rightMouseDown))
        pen.mouseDown(with: event(.leftMouseDown))
        pen.mouseUp(with: event(.leftMouseUp))
        #expect(!controller.isPenDown)
    }

    @Test(arguments: [
        NSWindow.didResignKeyNotification, NSWindow.willBeginSheetNotification, NSWindow.willCloseNotification,
        NSApplication.didResignActiveNotification,
    ])
    func losingTheWindowCancelsTheStroke(name: Notification.Name) {
        pen.mouseDown(with: event(.leftMouseDown))
        let object: Any = name == NSApplication.didResignActiveNotification ? NSApplication.shared : window
        NotificationCenter.default.post(name: name, object: object)
        #expect(!controller.isPenDown)
        #expect(phases.last == PenPhase.cancel.rawValue)
    }

    @Test func barrelButtonWhileHoveringIsAShortcutOnly() {
        pen.rightMouseDown(with: tabletEvent(.rightMouseDown, button: .right, pressure: 0))
        pen.rightMouseUp(with: tabletEvent(.rightMouseUp, button: .right, pressure: 0))
        #expect(shortcuts.keys == [.stylusPrimaryButton])
        #expect(!phases.contains(PenPhase.down.rawValue))
    }

    /// Item 6.
    @Test func removingTheViewMidStrokeRestoresCoalescing() {
        let before = NSEvent.isMouseCoalescingEnabled
        defer { NSEvent.isMouseCoalescingEnabled = before }
        NSEvent.isMouseCoalescingEnabled = true
        pen.mouseDown(with: event(.leftMouseDown))
        view.removeFromSuperview()
        #expect(NSEvent.isMouseCoalescingEnabled)
        #expect(!controller.isPenDown)
    }

    /// Item 5.
    @Test func lateDetachLeavesTheNewViewInPlace() {
        let newer = MacCanvas(controller: controller)
        newer.frame = view.frame
        pen.mouseDown(with: event(.leftMouseDown))
        view.detach()
        #expect(controller.host === newer)
    }

    /// Item 8.
    @Test func leavingTheViewEndsHover() {
        view.mouseMoved(with: event(.mouseMoved))
        view.mouseExited(with: event(.mouseMoved))
        #expect(phases == [PenPhase.hover.rawValue, PenPhase.cancel.rawValue])
    }
}
#endif
