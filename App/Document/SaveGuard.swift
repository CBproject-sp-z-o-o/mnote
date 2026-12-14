// mnote — GPL-3.0-or-later.
import AppKit
import ObjectiveC

/// Works around a main-thread deadlock when Save is invoked while a previous save is still starting.
///
/// SwiftUI's `Document` writes on an NSDocument background queue and blocks that thread on a semaphore until
/// the async `snapshot(contentType:)` (main-actor) has run. A second Save runs
/// `performActivityWithSynchronousWaiting` on the main thread, waiting for the first write to finish, so
/// the main-actor hop can never run: both wait forever (spinner, force-quit). So a Save that arrives while an
/// earlier one has not yet taken its snapshot is postponed (main loop stays free) until `snapshotTaken()`.
/// After the snapshot the write needs no main thread, so the second Save may block waiting for it.
@MainActor
enum SaveGuard {
    private static var installed = false
    /// Set when Save is dispatched, cleared by `snapshotTaken()` (or the 1 s fallback: a clean document never snapshots).
    private static var pendingSince: ContinuousClock.Instant?

    static func snapshotTaken() { pendingSince = nil }

    private static var isPending: Bool {
        guard let t = pendingSince else { return false }
        return ContinuousClock.now - t < .seconds(1)
    }

    static func install() {
        guard !installed, let m = class_getInstanceMethod(NSDocument.self, #selector(NSDocument.save(_:))) else { return }
        installed = true
        typealias Fn = @convention(c) (AnyObject, Selector, Any?) -> Void
        let original = unsafeBitCast(method_getImplementation(m), to: Fn.self)
        let sel = #selector(NSDocument.save(_:))
        let block: @convention(block) (AnyObject, Any?) -> Void = { doc, sender in
            nonisolated(unsafe) let (doc, sender) = (doc, sender)
            MainActor.assumeIsolated { perform { original(doc, sel, sender) } }
        }
        method_setImplementation(m, imp_implementationWithBlock(block))
    }

    private static func perform(_ save: @escaping () -> Void) {
        if isPending {
            nonisolated(unsafe) let save = save
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(20)) { MainActor.assumeIsolated { perform(save) } }
        } else {
            pendingSince = .now
            save()
        }
    }
}
