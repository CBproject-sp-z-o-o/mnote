#if os(macOS)
    import AppKit
    import MnoteCore
    import MnoteEngine

    /// Writing the document's own file, entirely off the main thread.
    ///
    /// AppKit's `save(to:)` ends with a synchronous Spotlight call on the main thread
    /// (`_MDItemMarkWithUserAndDate`, about 100 ms whatever the document's size), which would
    /// interrupt the pen at every autosave.
    enum InPlaceWrite {
        struct Done: Sendable {
            let saved: SaveResult
            let hash: String
            let modified: Date?
        }

        /// Whether the file can simply be replaced. A locked one is AppKit's to ask about.
        static func allowed(_ url: URL) -> Bool {
            var url = url
            url.removeAllCachedResourceValues()
            let locked = try? url.resourceValues(forKeys: [.isUserImmutableKey]).isUserImmutable
            return FileManager.default.isWritableFile(atPath: url.path(percentEncoded: false))
                && locked != true
        }

        /// One encode and replace at a time, so that older content never lands on newer. Taken only
        /// once coordination is granted: a write which waits for another application holds nothing.
        private nonisolated static let order = NSLock()

        /// Returns nil, having written nothing, if `writeGuard` refuses.
        /// - Parameter keepVersion: add the result to the versions under Revert To.
        static func replace(
            _ url: URL, engine: EngineDocument, writeGuard: WriteGuard,
            presenter: any NSFilePresenter & Sendable, keepVersion: Bool
        ) async throws -> Done? {
            try await withCheckedThrowingContinuation { continuation in
                // A thread of its own: coordination and the engine wait below.
                DispatchQueue.global(qos: .userInitiated).async {
                    var coordination: NSError?
                    var result: Result<Done?, any Error>?
                    NSFileCoordinator(filePresenter: presenter).coordinate(
                        writingItemAt: url, options: [], error: &coordination
                    ) { target in
                        result = Result {
                            order.lock()
                            defer { order.unlock() }
                            return try write(
                                target, engine: engine, writeGuard: writeGuard,
                                keepVersion: keepVersion)
                        }
                    }
                    continuation.resume(
                        with: result ?? .failure(coordination ?? CocoaError(.fileWriteUnknown)))
                }
            }
        }

        private static func write(
            _ target: URL, engine: EngineDocument, writeGuard: WriteGuard, keepVersion: Bool
        ) throws -> Done? {
            let url = target.resolvingSymlinksInPath()
            let name = url.lastPathComponent
            let saved = try blocking { try await engine.saveBytes(fileName: name) }
            let manager = FileManager.default
            // The only place a sandboxed app may prepare a replacement for a file it was given.
            let folder = try manager.url(
                for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url,
                create: true)
            defer { try? manager.removeItem(at: folder) }
            let replacement = folder.appending(path: name)
            try AtomicFile.writeSynced(saved.data, to: replacement)
            // Asked last: someone else may have written while we encoded.
            guard writeGuard.refusal(overwriting: try? Data(contentsOf: url)) == nil
            else { return nil }
            _ = try manager.replaceItemAt(url, withItemAt: replacement)
            let hash = contentHash(saved.data)
            writeGuard.base = hash
            if keepVersion { _ = try? NSFileVersion.addOfItem(at: url, withContentsOf: url) }
            var written = url
            written.removeAllCachedResourceValues()
            let modified = try? written.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate
            return Done(saved: saved, hash: hash, modified: modified)
        }
    }
#endif
