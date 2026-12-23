/// When the next draft is due: 3 s after the last change, and at most 30 s after the first change
/// which is not in a draft yet.
public struct DraftSchedule: Sendable {
    public var idle: Duration = .seconds(3)
    public var longest: Duration = .seconds(30)
    private var first: ContinuousClock.Instant?
    private var last: ContinuousClock.Instant?

    public init() {}

    public mutating func changed(at now: ContinuousClock.Instant) {
        first = first ?? now
        last = now
    }

    public mutating func written() {
        first = nil
        last = nil
    }

    public var due: ContinuousClock.Instant? {
        guard let first, let last else { return nil }
        // Encoding takes time too: start early enough to stay within the limit.
        return min(last + idle, first + longest - .seconds(2))
    }
}
