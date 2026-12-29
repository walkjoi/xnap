/// Frames per second to ask for. More frames mean less movement between them, so faster scrolling
/// can be followed, but only as long as each one is processed before the next arrives.
public struct CaptureRate {
    private static let rates = [60, 30, 20]
    private static let sampleCount = 10

    public private(set) var framesPerSecond: Int
    private var recent: [Double] = []

    public init(pixels: Int) {
        framesPerSecond = pixels <= 6_000_000 ? 60 : (pixels <= 10_000_000 ? 30 : 20)
    }

    /// Records how long a frame took, in seconds. Returns the new rate if it has to drop.
    public mutating func record(_ duration: Double) -> Int? {
        recent.append(duration)
        guard recent.count >= Self.sampleCount else { return nil }
        let average = recent.reduce(0, +) / Double(recent.count)
        recent.removeAll(keepingCapacity: true)
        guard average > 0.8 / Double(framesPerSecond),
              let slower = Self.rates.first(where: { $0 < framesPerSecond }) else { return nil }
        framesPerSecond = slower
        return slower
    }
}
