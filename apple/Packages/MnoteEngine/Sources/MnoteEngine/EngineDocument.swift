@_exported import CMnote
public import Foundation
@_exported import MnoteBindings

/// What a document reports, see `DocumentDelegate`.
public enum EngineEvent: Sendable {
    /// A newer frame can be acquired. Not repeated until `frame(after:)` was called.
    case frameReady
    case stateChanged(StateChange, UiState)
    case error(String)
    /// The engine crashed. Reopen the document from the last saved bytes.
    case poisoned(String)
}

private final class Relay: DocumentDelegate {
    let continuation: AsyncStream<EngineEvent>.Continuation

    init(_ continuation: AsyncStream<EngineEvent>.Continuation) {
        self.continuation = continuation
    }

    // Released with the engine thread.
    deinit { continuation.finish() }

    func frameReady() { continuation.yield(.frameReady) }
    func stateChanged(change: StateChange, state: UiState) {
        continuation.yield(.stateChanged(change, state))
    }
    func error(message: String) { continuation.yield(.error(message)) }
    func poisoned(message: String) { continuation.yield(.poisoned(message)) }
}

/// One open document.
///
/// The hot path (pen, camera, tick, frames) is here. Everything else is on `handle`.
/// All of it can be used from any thread.
public final class EngineDocument: Sendable {
    public let handle: DocumentHandle
    /// The id of the C interface.
    public let id: UInt64
    /// For one consumer. Ends when the document is closed.
    public let events: AsyncStream<EngineEvent>

    private init(_ handle: DocumentHandle, _ events: AsyncStream<EngineEvent>) {
        self.handle = handle
        self.id = handle.id()
        self.events = events
    }

    /// Call once at app start: does the engine's one-time setup in the background, so that the
    /// first stroke is not slow.
    public static func prewarm() {
        _ = EngineCore()
    }

    /// An empty document. See `EngineCore.defaultConfigJson()` for the shape of `configJSON`.
    public convenience init(configJSON: String? = nil) throws {
        let (events, continuation) = AsyncStream.makeStream(of: EngineEvent.self)
        let handle = try EngineCore().newDocument(configJson: configJSON, delegate: Relay(continuation))
        self.init(handle, events)
    }

    /// Throws `MnoteError.TooLarge` for a document which needs much memory: ask the user, then
    /// open it again with `allowLarge`.
    public static func open(
        data: Data, kind: FileKind = .rnote, configJSON: String? = nil, allowLarge: Bool = false
    ) async throws -> EngineDocument {
        let (events, continuation) = AsyncStream.makeStream(of: EngineEvent.self)
        let handle = try await EngineCore().open(
            data: data, kind: kind, configJson: configJSON, delegate: Relay(continuation),
            allowLarge: allowLarge)
        return EngineDocument(handle, events)
    }

    // Closing waits for the engine, which must not happen on the main thread.
    deinit {
        DispatchQueue.global(qos: .utility).async { [handle] in handle.close() }
    }

    /// Queue samples, oldest first. Returns the command number, 0 if the document takes none.
    @discardableResult
    public func push(_ samples: UnsafeBufferPointer<MnotePenSample>) -> UInt64 {
        mnote_pen_push(id, samples.baseAddress, samples.count)
    }

    /// Throw away the pen input since the last pen down, such as a palm's stroke once the Pencil
    /// arrives. Samples pushed before belong to it, samples pushed after do not. No undo step is
    /// added. Returns the command number, 0 if the document takes none.
    @discardableResult
    public func discardCurrentInput() -> UInt64 {
        mnote_pen_discard(id)
    }

    @discardableResult
    public func push(_ samples: [MnotePenSample]) -> UInt64 {
        samples.withUnsafeBufferPointer { push($0) }
    }

    @discardableResult
    public func setCamera(_ camera: MnoteCamera) -> UInt64 {
        withUnsafePointer(to: camera) { mnote_camera_set(id, $0) }
    }

    @discardableResult
    public func tick(targetTime: Double) -> UInt64 {
        mnote_tick(id, targetTime)
    }

    /// The newest frame, or nil if there is none newer than `seq`. Pass 0 for any.
    public func frame(after seq: UInt64 = 0) -> Frame? {
        mnote_frame_acquire(id, seq).map(Frame.init)
    }
}

/// An immutable snapshot of what to draw. The buffers are valid as long as the frame is.
///
/// Swift may release an object right after its last use, which can be before a pointer taken from
/// it is read. Read the buffers inside `withView` or `withImages`, or keep the frame alive with
/// `withExtendedLifetime`.
public final class Frame: @unchecked Sendable {
    private let handle: OpaquePointer
    private let pointer: UnsafePointer<MnoteFrameView>

    fileprivate init(_ handle: OpaquePointer) {
        self.handle = handle
        self.pointer = mnote_frame_view(handle)
    }

    deinit {
        mnote_frame_release(handle)
    }

    /// Everything in the frame. The pointers in it are valid for the duration of `body`.
    public func withView<R>(_ body: (MnoteFrameView) throws -> R) rethrows -> R {
        try withExtendedLifetime(self) { try body(pointer.pointee) }
    }

    /// The images and their pixels, valid for the duration of `body`.
    public func withImages<R>(_ body: (UnsafeBufferPointer<MnoteImage>) throws -> R) rethrows -> R {
        try withExtendedLifetime(self) { try body(images) }
    }

    public var view: MnoteFrameView { pointer.pointee }
    public var seq: UInt64 { pointer.pointee.seq }
    public var images: UnsafeBufferPointer<MnoteImage> {
        .init(start: view.images, count: view.image_count)
    }
    public var placeholders: UnsafeBufferPointer<MnoteRect> {
        .init(start: view.placeholders, count: view.placeholder_count)
    }
    public var overlayItems: UnsafeBufferPointer<MnoteOverlayItem> {
        .init(start: view.items, count: view.item_count)
    }
    public var path: UnsafeBufferPointer<MnotePathElement> {
        .init(start: view.path, count: view.path_count)
    }
    public var dashes: UnsafeBufferPointer<Double> {
        .init(start: view.dashes, count: view.dash_count)
    }
    public var rasters: UnsafeBufferPointer<MnoteRaster> {
        .init(start: view.rasters, count: view.raster_count)
    }
    /// The overlay groups, empty unless `handle.setOverlayGroups(enabled: true)`.
    public var groups: UnsafeBufferPointer<MnoteGroup> {
        .init(start: view.groups, count: view.group_count)
    }
}

/// A group's display list, in group coordinates. Valid while a frame which shows it is.
extension MnoteGroupContent {
    public var overlayItems: UnsafeBufferPointer<MnoteOverlayItem> {
        .init(start: items, count: item_count)
    }
    public var pathElements: UnsafeBufferPointer<MnotePathElement> {
        .init(start: path, count: path_count)
    }
    public var dashLengths: UnsafeBufferPointer<Double> {
        .init(start: dashes, count: dash_count)
    }
    public var rasterImages: UnsafeBufferPointer<MnoteRaster> {
        .init(start: rasters, count: raster_count)
    }
}
