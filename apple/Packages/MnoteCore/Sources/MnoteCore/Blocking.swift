import Foundation
import Synchronization

/// Wait for async engine work on a thread that AppKit/UIKit gave us for blocking IO.
///
/// Safe with the engine: it runs on its own threads and never waits for the caller's thread.
public func blocking<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) throws -> T {
    let semaphore = DispatchSemaphore(value: 0)
    let result = Box<Result<T, any Error>?>(nil)
    Task.detached(priority: .userInitiated) {
        do {
            let value = try await body()
            result.value = .success(value)
        } catch {
            result.value = .failure(error)
        }
        semaphore.signal()
    }
    semaphore.wait()
    return try result.value!.get()
}

/// A lock around one value, for state which `nonisolated` document callbacks read.
public final class Box<Value: Sendable>: Sendable {
    private let storage: Mutex<Value>

    public init(_ value: sending Value) {
        storage = Mutex(value)
    }

    /// Read and change in one step.
    public func withLock<R>(_ body: (inout sending Value) throws -> sending R) rethrows -> R {
        try storage.withLock(body)
    }

    public var value: Value {
        get { storage.withLock { $0 } }
        set { storage.withLock { $0 = newValue } }
    }
}
