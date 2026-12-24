import Darwin
import Foundation
import Testing

@testable import MnoteCore

@Suite struct SafeReplaceTests {
    let folder = safetyDirectory()
    var file: URL { folder.appending(path: "a.rnote") }
    var rescue: URL { folder.appending(path: "rescue") }
    let old = Data("old".utf8)
    let ours = Data("ours".utf8)
    let theirs = Data("theirs".utf8)

    private func replace(swap: Bool? = nil, meanwhile: (() -> Void)? = nil) throws
        -> SafeReplace.Outcome
    {
        try SafeReplace.replace(
            file, with: ours, base: contentHash(old), rescue: rescue, swap: swap,
            meanwhile: meanwhile)
    }

    /// Second review, item 1: a sync client renames its file into place while we save.
    @Test func aFileArrivingDuringTheSaveStays() throws {
        try old.write(to: file)
        let outcome = try replace { try? theirs.write(to: file, options: .atomic) }
        #expect(outcome == .changedByOthers)
        #expect(try Data(contentsOf: file) == theirs)
    }

    @Test func replacesAndKeepsTheMetadata() throws {
        try old.write(to: file)
        let created = Date(timeIntervalSince1970: 1_000_000_000)
        var url = file
        var values = URLResourceValues()
        values.creationDate = created
        try url.setResourceValues(values)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(setxattr(file.path, "com.apple.metadata:_kMDItemUserTags", "tag", 3, 0, 0) == 0)
        #expect(try replace() == .replaced)
        url.removeAllCachedResourceValues()
        let after = try url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        #expect(try Data(contentsOf: file) == ours)
        #expect(after.creationDate == created)
        #expect(after.contentModificationDate! > Date(timeIntervalSinceNow: -60))
        #expect(getxattr(file.path, "com.apple.metadata:_kMDItemUserTags", nil, 0, 0, 0) == 3)
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions]
        #expect(mode as? Int == 0o600)
    }

    @Test func aDeletedFileIsNotRecreatedSilently() throws {
        #expect(try replace() == .deleted)
        try old.write(to: file)
        #expect(try replace { try? FileManager.default.removeItem(at: file) } == .deleted)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    /// Item 7: what cannot be read is not overwritten.
    @Test func anUnreadableFileIsLeftAlone() throws {
        try theirs.write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        #expect(try replace() == .unreadable)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(try Data(contentsOf: file) == theirs)
    }

    @Test func aVolumeWithoutSwappingStillChecks() throws {
        try theirs.write(to: file)
        #expect(try replace(swap: false) == .changedByOthers)
        try old.write(to: file)
        #expect(try replace(swap: false) == .replaced)
    }
}
