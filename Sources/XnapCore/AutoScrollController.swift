import Foundation

/// Decides when and how far to scroll during auto-scroll. Pure: the driver feeds it frame results
/// and the clock, and performs what it returns.
///
/// It takes one step at a time, waits for the page to settle and looks where it ended up, because
/// apps scale, delay, animate or invert scroll events. A step that went too far is taken back.
public struct AutoScrollController {
    public struct Configuration: Sendable {
        /// Distance per step, as a share of the rows that scroll.
        public var stepFraction = 0.4
        /// Pause after each settled step, in seconds.
        public var pause = 0.06

        public init(stepFraction: Double = 0.4, pause: Double = 0.06) {
            self.stepFraction = stepFraction
            self.pause = pause
        }
    }

    public enum StopReason: Equatable, Sendable {
        /// The page no longer moves.
        case reachedEnd
        /// Scroll events have no effect at all.
        case notScrolling
        /// Steps kept ending somewhere that couldn't be placed.
        case lostTrack
    }

    public enum Action: Equatable, Sendable {
        case wait
        /// Scroll by this many points; positive should move down the page.
        case scroll(Int)
        case stop(StopReason)
    }

    private enum Phase: Equatable {
        case ready(at: Double)
        /// Waiting for the effect of a step.
        case stepping
        /// Waiting for the effect of taking a step back.
        case returning
        case stopped
    }

    /// Nothing changed for this long: the page has settled.
    static let settleTime = 0.12
    /// How long an app may take to react to a step.
    static let responseTime = 0.5
    /// A video never settles, so stop waiting at some point.
    static let maximumWait = 1.5
    static let stallPauses = [0.2, 0.4, 0.8, 1.2]
    static let maximumReturns = 5
    static let maximumFailures = 6

    private let configuration: Configuration
    /// Rows that scroll, in pixels. Shrinks once fixed bars are found.
    public var bandHeight: Int

    private var phase: Phase = .ready(at: 0)
    private var sent = 0
    private var sentAt = 0.0
    private var lastChange: Double?
    private var offset = 0
    private var offsetBefore = 0
    private var isPlaced = true
    /// Pixels the page moves per point sent; unknown until it has moved.
    private var gain: Double?
    /// 1, or -1 if this app scrolls the other way.
    private var direction = 1
    private var stalls = 0
    private var returns = 0
    private var failures = 0
    private var stepScale = 1.0

    /// - Parameters:
    ///   - bandHeight: height of the scrolling part of the region, in pixels.
    ///   - offset: scroll position the stitcher currently reports.
    public init(configuration: Configuration = Configuration(), bandHeight: Int, offset: Int = 0) {
        self.configuration = configuration
        self.bandHeight = bandHeight
        self.offset = offset
        offsetBefore = offset
    }

    /// Reports a processed frame.
    /// - Parameters:
    ///   - offset: scroll position of the last frame that could be placed.
    ///   - isPlaced: whether this frame was the one placed.
    ///   - time: when the frame was captured, not when it was processed.
    public mutating func frame(offset: Int, isPlaced: Bool, at time: Double) {
        let changed = offset != self.offset || isPlaced != self.isPlaced || !isPlaced
        self.offset = offset
        self.isPlaced = isPlaced
        // Frames from before the step say nothing about its effect.
        if changed, time >= sentAt { lastChange = time }
    }

    /// Call regularly: a page at rest produces no frames.
    public mutating func tick(at time: Double) -> Action {
        switch phase {
        case .stopped:
            return .wait
        case .ready(let start):
            return time >= start ? step(at: time) : .wait
        case .stepping, .returning:
            guard hasSettled(at: time) else { return .wait }
            return phase == .returning ? evaluateReturn(at: time) : evaluateStep(at: time)
        }
    }

    private func hasSettled(at time: Double) -> Bool {
        if time - sentAt >= Self.maximumWait { return true }
        guard let lastChange else { return time - sentAt >= Self.responseTime }
        return time - lastChange >= Self.settleTime
    }

    // MARK: - Steps

    private mutating func step(at time: Double) -> Action {
        // Start small: until the page has moved there's no telling how far it goes.
        // At a suspected end, small steps are enough to see whether it moves again.
        let target = Double(max(1, bandHeight)) * (gain == nil ? 0.05 : stalls > 0 ? 0.1 : min(0.5, configuration.stepFraction) * stepScale)
        var points = target / max(gain ?? 2, 0.05)
        if gain != nil, sent != 0 { points = min(points, Double(abs(sent)) * 2) }
        phase = .stepping
        return send(max(1, Int(points.rounded())) * direction, at: time)
    }

    private mutating func send(_ points: Int, at time: Double) -> Action {
        sent = points
        sentAt = time
        lastChange = nil
        if phase == .stepping { offsetBefore = offset }
        return .scroll(points)
    }

    private mutating func stop(_ reason: StopReason) -> Action {
        phase = .stopped
        return .stop(reason)
    }

    private mutating func evaluateStep(at time: Double) -> Action {
        guard isPlaced else {
            failures += 1
            if failures > Self.maximumFailures { return stop(.lostTrack) }
            returns = 0
            phase = .returning
            return send(-sent, at: time)
        }

        let moved = offset - offsetBefore
        if moved == 0 { return evaluateStall(at: time) }
        if gain == nil, moved < 0 {
            if direction < 0 {
                // Tried backwards because forwards did nothing, and it went up: this was the end.
                return stop(.reachedEnd)
            }
            direction = -1
        }
        // Trust larger readings at once; they are the risky ones. The end of the page only shortens a step.
        let measured = Double(abs(moved)) / Double(max(1, abs(sent)))
        gain = max(measured, gain.map { 0.7 * $0 + 0.3 * measured } ?? 0)
        stalls = 0
        failures = 0
        stepScale = min(1, stepScale * 1.5)
        phase = .ready(at: time + configuration.pause)
        return .wait
    }

    private mutating func evaluateStall(at time: Double) -> Action {
        stalls += 1
        if gain == nil, stalls == 2 {
            if direction < 0 { return stop(.notScrolling) }
            direction = -1
            stalls = 0
        } else if stalls > Self.stallPauses.count {
            return stop(.reachedEnd)
        }
        phase = .ready(at: time + (stalls == 0 ? 0 : Self.stallPauses[stalls - 1]))
        return .wait
    }

    /// The step was taken back; go on with smaller ones once the frame can be placed again.
    private mutating func evaluateReturn(at time: Double) -> Action {
        if isPlaced {
            stepScale /= 2
            if gain == nil { gain = Double(max(1, bandHeight)) / Double(max(1, abs(sent))) }
            phase = .ready(at: time + configuration.pause)
            return .wait
        }
        returns += 1
        if returns >= Self.maximumReturns { return stop(.lostTrack) }
        return send(sent / 2 == 0 ? sent.signum() : (returns == 1 ? sent / 2 : sent), at: time)
    }
}
