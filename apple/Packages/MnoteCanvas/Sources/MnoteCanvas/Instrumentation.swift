import os

let signposter = OSSignposter(subsystem: "app.mnote.canvas", category: .pointsOfInterest)

/// Times of the last frames and of input reaching the screen.
public struct CanvasStatistics: Sendable {
    public struct Series: Sendable {
        public private(set) var values: [Double] = []
        var limit = 2000

        mutating func add(_ value: Double) {
            values.append(value)
            if values.count > limit { values.removeFirst(values.count - limit) }
        }

        public func percentile(_ p: Double) -> Double {
            guard !values.isEmpty else { return 0 }
            let sorted = values.sorted()
            return sorted[min(sorted.count - 1, Int(p * Double(sorted.count)))]
        }
    }

    /// CPU time to build a frame, seconds.
    public var cpu = Series()
    public var gpu = Series()
    /// Between presented frames while active.
    public var interval = Series()
    /// From the timestamp of a sample to the presentation of the frame showing it.
    public var inputToPresent = Series()
    /// How long `nextDrawable` held the main thread.
    public var drawableWait = Series()
    public var textureBytes = 0
    public var frames = 0
    public var displayRefresh: Double

    public init(displayRefresh: Double = 1.0 / 60) { self.displayRefresh = displayRefresh }

    public var summary: String {
        func ms(_ s: Series) -> String {
            String(format: "p50 %.2f p95 %.2f max %.2f ms (n=%d)", s.percentile(0.5) * 1000,
                s.percentile(0.95) * 1000, s.percentile(1) * 1000, s.values.count)
        }
        let latency = inputToPresent.percentile(0.95)
        return """
            cpu \(ms(cpu))
            gpu \(ms(gpu))
            interval \(ms(interval))
            drawable wait \(ms(drawableWait))
            input-to-present \(ms(inputToPresent)) = \(String(format: "%.2f", latency / displayRefresh)) refreshes at p95
            textures \(textureBytes >> 20) MB, frames \(frames), refresh \(String(format: "%.0f", 1 / displayRefresh)) Hz
            """
    }
}
