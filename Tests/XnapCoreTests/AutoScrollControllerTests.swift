import Foundation
import Testing
@testable import XnapCore

/// An app being scrolled, with a clock. Positions are in pixels, events in points.
private struct SimulatedApp {
    var end = 12_000.0
    var position = 0.0
    /// Pixels moved per point.
    var gain = 2.0
    /// Seconds before an event has any effect.
    var latency = 0.02
    /// Time constant of smooth scrolling or momentum; 0 jumps at once.
    var glide = 0.0
    /// Content below this row appears only some time after it was first reached.
    var lazyRow: Double?
    var lazyDelay = 0.0
    /// Seconds from capture to the controller hearing about a frame.
    var processing = 0.015
    /// Every n-th frame never arrives.
    var dropEvery = 0
    /// The matcher refuses every n-th frame that moved, for no good reason.
    var refuseEvery = 0
    /// Height of the scrolling band; a frame is placed if it moved at most 92% of it.
    var band = 1400.0

    private var target = 0.0
    private var pending: [(at: Double, delta: Double)] = []
    private var reachedLazyRow: Double?

    init(_ configure: (inout SimulatedApp) -> Void = { _ in }) { configure(&self); target = position }

    mutating func post(_ points: Int, at time: Double) { pending.append((time + latency, Double(points) * gain)) }

    mutating func advance(to time: Double, by dt: Double) {
        for event in pending where event.at <= time { target += event.delta }
        pending.removeAll { $0.at <= time }
        var limit = end
        if let lazyRow {
            if target >= lazyRow, reachedLazyRow == nil { reachedLazyRow = time }
            if reachedLazyRow.map({ time - $0 < lazyDelay }) ?? true { limit = lazyRow }
        }
        target = min(limit, max(0, target))
        position = glide == 0 ? target : position + (target - position) * min(1, dt / glide)
        if abs(target - position) < 0.5 { position = target }
    }
}

private struct RunResult: CustomStringConvertible {
    var reason: AutoScrollController.StopReason?
    var covered = 0
    var seconds = 0.0
    var steps = 0
    var description: String { "\(reason.map { "\($0)" } ?? "NEVER ENDED"), covered \(covered) in \(String(format: "%.1f", seconds)) s, \(steps) steps" }
}

private func run(_ app: SimulatedApp, _ configuration: AutoScrollController.Configuration = .init(),
                 place: ((Int) -> (offset: Int, isPlaced: Bool))? = nil) -> RunResult {
    var app = app, result = RunResult()
    let start = Int(app.position)
    var controller = AutoScrollController(configuration: configuration, bandHeight: Int(app.band))
    var matched = 0, shown = start, frames = 0, moves = 0
    var arriving: [(at: Double, captured: Double, position: Int)] = []
    let dt = 1.0 / 60
    var time = 100.0
    while time < 400 {
        time += dt
        app.advance(to: time, by: dt)
        let position = Int(app.position.rounded())
        if position != shown { // like ScreenCaptureKit, only report changes
            shown = position
            frames += 1
            if app.dropEvery == 0 || frames % app.dropEvery != 0 || app.position == app.end {
                arriving.append((time + app.processing, time, position - start))
            }
        }
        while let next = arriving.first, next.at <= time {
            arriving.removeFirst()
            moves += 1
            var isPlaced = abs(Double(next.position - matched)) <= 0.92 * app.band
            if app.refuseEvery > 0, moves % app.refuseEvery == 0 { isPlaced = false }
            if let place { (matched, isPlaced) = place(next.position) } else if isPlaced { matched = next.position }
            result.covered = max(result.covered, matched)
            controller.frame(offset: matched, isPlaced: isPlaced, at: next.captured)
        }
        switch controller.tick(at: time) {
        case .wait: break
        case .scroll(let points):
            result.steps += 1
            app.post(points, at: time)
        case .stop(let reason):
            result.reason = reason
            result.seconds = time - 100
            return result
        }
    }
    return result
}

@Suite("AutoScrollController")
struct AutoScrollControllerTests {
    struct Scenario: CustomTestStringConvertible, Sendable {
        var testDescription: String
        var configure: @Sendable (inout SimulatedAppBox) -> Void
        init(_ name: String, _ configure: @escaping @Sendable (inout SimulatedAppBox) -> Void) {
            testDescription = name
            self.configure = configure
        }
    }
    /// Lets the private simulator be configured from a parameter list.
    struct SimulatedAppBox { fileprivate var app = SimulatedApp() }

    @Test(arguments: [
        Scenario("plain") { _ in },
        Scenario("tall bars, 20% band") { $0.app.band = 280 },
        Scenario("4x events") { $0.app.gain = 8 },
        Scenario("12x events") { $0.app.gain = 24 },
        Scenario("40x events") { $0.app.gain = 80 },
        Scenario("weak events") { $0.app.gain = 0.6 },
        Scenario("inverted") { $0.app.gain = -2 },
        Scenario("inverted, strong") { $0.app.gain = -16 },
        Scenario("smooth scrolling") { $0.app.glide = 0.12 },
        Scenario("long momentum") { $0.app.glide = 0.35 },
        Scenario("slow app") { $0.app.latency = 0.3 },
        Scenario("late frames") { $0.app.processing = 0.25 },
        Scenario("dropped frames") { $0.app.glide = 0.1; $0.app.dropEvery = 3 },
        Scenario("matcher refusals") { $0.app.glide = 0.1; $0.app.refuseEvery = 5 },
        Scenario("refusals after jumps") { $0.app.refuseEvery = 4 },
        Scenario("slow loading") { $0.app.lazyRow = 6000; $0.app.lazyDelay = 2.5 },
    ])
    func capturesTheWholePage(_ scenario: Scenario) {
        var box = SimulatedAppBox()
        scenario.configure(&box)
        for step in [0.25, 0.4, 0.5] {
            let result = run(box.app, .init(stepFraction: step))
            print("auto \(scenario.testDescription) \(step): \(result)")
            #expect(result.reason == .reachedEnd, "\(result)")
            #expect(result.covered == Int(box.app.end), "\(result)")
        }
    }

    @Test func stopsAtOnceWhenStartedAtTheEnd() {
        let result = run(SimulatedApp { $0.position = 12_000 })
        #expect(result.reason == .reachedEnd && result.covered == 0 && result.seconds < 6, "\(result)")
    }

    @Test func saysWhenNothingScrolls() {
        let result = run(SimulatedApp { $0.gain = 0 })
        #expect(result.reason == .notScrolling && result.seconds < 6, "\(result)")
    }

    @Test func givesUpWhenNothingCanBePlaced() {
        let result = run(SimulatedApp(), place: { _ in (0, false) })
        #expect(result.reason == .lostTrack && result.seconds < 20, "\(result)")
    }

    @Test func neverSendsAStepBeforeThePreviousOneSettled() {
        var controller = AutoScrollController(bandHeight: 1000)
        guard case .scroll = controller.tick(at: 10) else { Issue.record("expected a first step"); return }
        var time = 10.0
        for i in 1...20 { // still gliding
            time += 0.05
            controller.frame(offset: i * 3, isPlaced: true, at: time)
            #expect(controller.tick(at: time) == .wait)
        }
    }

    @Test func ignoresFramesFromBeforeTheStep() {
        var controller = AutoScrollController(bandHeight: 1000)
        _ = controller.tick(at: 10)
        controller.frame(offset: 0, isPlaced: false, at: 9.9)
        controller.frame(offset: 0, isPlaced: true, at: 9.95)
        // Without a newer frame the step gets its full response time.
        #expect(controller.tick(at: 10.3) == .wait)
    }

    /// The controller together with the real stitcher.
    @Test(arguments: [2.0, 9.0, -2.0]) func stitchesAPageThroughTheRealMatcher(_ gain: Double) {
        let page = makePage(.list, width: 400, height: 3000, seed: 91, fontSize: 14)
        let stitcher = ScrollStitcher()
        stitcher.add(page.rows(0..<600))
        let app = SimulatedApp { $0.end = 2400; $0.band = 600; $0.gain = gain; $0.glide = 0.05 }
        let result = run(app, place: { position in
            let outcome = stitcher.add(page.rows(position..<(position + 600)))
            return (stitcher.currentOffset, outcome != .lostTrack && outcome != .ambiguous)
        })
        print("auto real matcher \(gain): \(result)")
        #expect(result.reason == .reachedEnd, "\(result)")
        #expect(stitcher.makeBitmap() == page)
    }
}
