// mnote — GPL-3.0-or-later.
// rnote-cli `--on-conflict` handling for output files that already exist.
import Foundation

public enum OnConflict: String, Sendable, CaseIterable { case ask, overwrite, skip, suffix }

public struct ConflictResolver {
    /// Answer of the interactive prompt; `always` makes the choice stick for the rest of the run.
    public typealias Prompt = (URL) -> (choice: OnConflict, always: Bool)?
    public var policy: OnConflict
    private var sticky: OnConflict?
    private let prompt: Prompt?

    /// `prompt` is only consulted for `.ask`; without one (non-interactive) `.ask` throws on the first conflict.
    public init(policy: OnConflict, prompt: Prompt? = nil) { self.policy = policy; self.prompt = prompt }

    /// The path to write, or nil to skip. Paths that do not exist are returned unchanged.
    public mutating func resolve(_ url: URL) throws -> URL? {
        guard FileManager.default.fileExists(atPath: url.path) else { return url }
        var choice = sticky ?? policy
        if choice == .ask {
            guard let prompt else {
                throw IOError.invalid("File conflict for \"\(url.path)\" and the terminal is not interactive. Supply --on-conflict.")
            }
            while choice == .ask {
                guard let answer = prompt(url) else { throw IOError.invalid("No answer for the file conflict of \"\(url.path)\".") }
                choice = answer.choice
                if answer.always { sticky = choice }
            }
        }
        switch choice {
        case .ask, .overwrite: return url
        case .skip: return nil
        case .suffix:
            let stem = url.deletingPathExtension().lastPathComponent, ext = url.pathExtension
            var i = 0, out = url
            while FileManager.default.fileExists(atPath: out.path) {
                i += 1
                out = url.deletingLastPathComponent().appendingPathComponent(ext.isEmpty ? "\(stem)_\(i)" : "\(stem)_\(i).\(ext)")
            }
            return out
        }
    }
}
