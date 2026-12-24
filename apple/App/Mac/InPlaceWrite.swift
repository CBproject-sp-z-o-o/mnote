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

        enum Written: Sendable {
            case done(Done)
            /// Someone else's content is in the file, or writing is blocked.
            case refused
            case deleted
        }

        /// Whether the file can simply be replaced. A locked one is AppKit's to ask about.
        static func allowed(_ url: URL) -> Bool {
            var url = url
            url.removeAllCachedResourceValues()
            let locked = try? url.resourceValues(forKeys: [.isUserImmutableKey]).isUserImmutable
            // A deleted one: the replacement finds that out and says so.
            if !FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
                return true
            }
            return FileManager.default.isWritableFile(atPath: url.path(percentEncoded: false))
                && locked != true
        }

        /// One encode and replace at a time, so that older content never lands on newer. Taken only
        /// once coordination is granted: a write which waits for another application holds nothing.
        private nonisolated static let order = NSLock()

        /// What a document needs to know between its writes.
        struct Keeping: Sendable {
            /// When an earlier content of the file was last added to its versions.
            let versions: Box<Date?>
            /// Told where a version is which could not stay in the file.
            let kept: @Sendable (URL) -> Void
        }

        /// As often as macOS documents keep a version while they are edited.
        private nonisolated static let versionSpacing: TimeInterval = 3600

        /// - Parameter keepVersion: add the result to the versions under Revert To.
        static func replace(
            _ url: URL, engine: EngineDocument, writeGuard: WriteGuard,
            presenter: any NSFilePresenter & Sendable, keepVersion: Bool, keeping: Keeping
        ) async throws -> Written {
            try await withCheckedThrowingContinuation { continuation in
                // A thread of its own: coordination and the engine wait below.
                DispatchQueue.global(qos: .userInitiated).async {
                    var coordination: NSError?
                    var result: Result<Written, any Error>?
                    NSFileCoordinator(filePresenter: presenter).coordinate(
                        writingItemAt: url, options: [], error: &coordination
                    ) { target in
                        result = Result {
                            order.lock()
                            defer { order.unlock() }
                            return try write(
                                target, engine: engine, writeGuard: writeGuard,
                                keepVersion: keepVersion, keeping: keeping)
                        }
                    }
                    continuation.resume(
                        with: result ?? .failure(coordination ?? CocoaError(.fileWriteUnknown)))
                }
            }
        }

        /// Encodes and replaces. The caller holds file coordination.
        nonisolated static func write(
            _ target: URL, engine: EngineDocument, writeGuard: WriteGuard, keepVersion: Bool,
            keeping: Keeping
        ) throws -> Written {
            let url = target.resolvingSymlinksInPath()
            let name = url.lastPathComponent
            let saved = try blocking { try await engine.saveBytes(fileName: name) }
            // What is about to be overwritten: the content as it was opened, then one an hour.
            if !writeGuard.blocked,
                keeping.versions.value.map({ -$0.timeIntervalSinceNow >= versionSpacing }) ?? true,
                (try? NSFileVersion.addOfItem(at: url, withContentsOf: url)) != nil
            {
                keeping.versions.value = .now
            }
            switch try replaceDocument(
                at: url, with: saved.data, guardedBy: writeGuard, kept: keeping.kept)
            {
            case .replaced: break
            case .deleted: return .deleted
            case .changedByOthers, .unreadable, .keptAside: return .refused
            }
            let hash = contentHash(saved.data)
            if keepVersion, (try? NSFileVersion.addOfItem(at: url, withContentsOf: url)) != nil {
                keeping.versions.value = .now
            }
            var written = url
            written.removeAllCachedResourceValues()
            let modified = try? written.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate
            return .done(Done(saved: saved, hash: hash, modified: modified))
        }
    }
#endif
