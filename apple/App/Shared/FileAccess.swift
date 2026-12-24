import Foundation
import MnoteCore

enum FileRead: Sendable {
    case data(Data)
    case missing
    case unreadable
}

/// A presenter is only handed to a file coordinator, which may be done from any thread.
nonisolated struct Presenter: @unchecked Sendable {
    let value: any NSFilePresenter
}

/// The file as others left it: coordinated, so that nobody is halfway through writing it, and off
/// the calling actor.
@concurrent nonisolated func coordinatedRead(
    _ url: URL, presenter: Presenter
) async -> FileRead {
    var error: NSError?
    var result = FileRead.unreadable
    NSFileCoordinator(filePresenter: presenter.value).coordinate(
        readingItemAt: url, options: .withoutChanges, error: &error
    ) { url in
        do { result = .data(try Data(contentsOf: url)) } catch CocoaError.fileReadNoSuchFile {
            result = .missing
        } catch {}
    }
    if error?.code == NSFileReadNoSuchFileError { result = .missing }
    return result
}

/// The replacement of a document's own file: `SafeReplace`, against what the session expects there.
/// - Parameter kept: told where a version is which could not stay in the file.
nonisolated func replaceDocument(
    at url: URL, with data: Data, guardedBy writeGuard: WriteGuard, kept: (URL) -> Void
) throws -> SafeReplace.Outcome {
    guard !writeGuard.blocked else { return .changedByOthers }
    var meanwhile: (() -> Void)?
    #if DEBUG
        meanwhile = Testing.race.withLock { race in
            defer { race = nil }
            return race
        }
    #endif
    var outcome = try SafeReplace.replace(
        url, with: data, base: writeGuard.base, rescue: AppDirectories.backups,
        journal: AppDirectories.pending, meanwhile: meanwhile)
    if case .keptAside(let copy, let then) = outcome {
        kept(copy)
        outcome = then
    }
    switch outcome {
    case .replaced: writeGuard.base = contentHash(data)
    case .unreadable:
        throw CocoaError(
            .fileReadNoPermission,
            userInfo: [
                NSLocalizedDescriptionKey:
                    "The file cannot be read, so it was not overwritten. Your changes are kept.",
                NSURLErrorKey: url,
            ])
    case .changedByOthers, .deleted, .keptAside: break
    }
    return outcome
}
