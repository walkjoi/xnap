import Foundation
import Testing
@testable import XnapCore

#if DEBUG
private let isOptimized = false
#else
private let isOptimized = true
#endif

/// Many scroll distances over many kinds of pages. The rule under test: a frame is either placed
/// correctly or declined. Slow without optimization, so `make verify` runs it in a release build.
@Suite("StitchingMatrix", .enabled(if: isOptimized, "run with `make verify`"))
struct StitchingMatrixTests {
    struct Pair {
        var first: Bitmap, second: Bitmap
        /// Nil if the second frame shares nothing with the first, or the page didn't move.
        var shift: Int?
    }

    struct Tally: CustomStringConvertible {
        var correct = 0, wrong = 0, declined = 0, still = 0
        var examples: [String] = []
        var description: String { "correct \(correct) WRONG \(wrong) declined \(declined) still \(still) \(examples.prefix(3).joined(separator: " "))" }
    }

    /// Different from the seeds the thresholds were tuned on.
    static let seeds: [UInt64] = ProcessInfo.processInfo.environment["XNAP_SEEDS"]?
        .split(separator: ",").compactMap { UInt64($0) } ?? [7001, 7002]
    static let samples = 20

    static func tally(_ make: @escaping @Sendable (UInt64, Int) -> Pair) -> Tally {
        nonisolated(unsafe) var result = Tally()
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: seeds.count * samples) { i in
            let pair = make(seeds[i / samples], i % samples)
            let stitcher = ScrollStitcher()
            stitcher.add(pair.first)
            let outcome = stitcher.add(pair.second)
            lock.withLock {
                switch outcome {
                case .scrolled(let delta, _):
                    if let shift = pair.shift, abs(delta - shift) <= 1 { result.correct += 1 } else {
                        result.wrong += 1
                        result.examples.append("\(pair.shift.map(String.init) ?? "none")→\(delta)")
                    }
                case .unchanged: result.still += 1
                default: result.declined += 1
                }
            }
        }
        return result
    }

    struct Case: CustomTestStringConvertible, Sendable {
        var name: String
        var size = (width: 1000, height: 1000)
        /// Share of reachable frames that must be placed.
        var required = 0.95
        var maxShift = 0.85
        var fraction = 0.0
        var page: @Sendable (UInt64) -> Bitmap
        /// Turns the bare viewport into what the screen shows. Arguments: viewport, sample, is second frame, shift.
        var decorate: @Sendable (Bitmap, Int, Bool, Int) -> Bitmap = { view, _, _, _ in view }
        var testDescription: String { name }
    }

    static func page(_ kind: PageKind, dark: Bool = false) -> @Sendable (UInt64) -> Bitmap {
        { makePage(kind, width: 1000, height: 9000, seed: $0, dark: dark) }
    }
    static let sidebar = makePage(.list, width: 1000, height: 4000, seed: 555, dark: true)
    static let photo = makePage(.photo, width: 1000, height: 1000, seed: 556)
    static let header = makePage(.article, width: 1000, height: 400, seed: 557)
    static let blankPhoto = Bitmap(width: 1000, height: 1000, pixels: [UInt8](repeating: 235, count: 4_000_000))

    static let cases: [Case] = [
        Case(name: "article", page: page(.article)),
        Case(name: "list", page: page(.list)),
        // A single card or line in the overlap may be a repeat, so long movements are declined more often.
        Case(name: "cards", required: 0.8, page: page(.cards)),
        Case(name: "code, dark", page: page(.code, dark: true)),
        Case(name: "price table", page: page(.table)),
        Case(name: "numbered list", page: page(.numbered)),
        Case(name: "log", page: page(.log)),
        Case(name: "photo", page: page(.photo)),
        Case(name: "sparse", required: 0.5, page: page(.sparse)),
        Case(name: "identical rows", required: 0, page: page(.identical)),
        Case(name: "article, half pixel", required: 0.9, fraction: 0.5, page: page(.article)),
        Case(name: "list, half pixel", required: 0.9, fraction: 0.5, page: page(.list)),
        Case(name: "sticky header", maxShift: 0.7, page: page(.list), decorate: { view, _, _, _ in
            view.pasting(header, x: 0..<1000, y: 0..<100)
        }),
        Case(name: "static sidebar, article", maxShift: 0.7, page: page(.article), decorate: { view, _, _, _ in
            view.pasting(sidebar, x: 0..<250, y: 0..<1000)
        }),
        Case(name: "static sidebar, list", required: 0.4, maxShift: 0.7, page: page(.list), decorate: { view, _, _, _ in
            view.pasting(sidebar, x: 0..<250, y: 0..<1000)
        }),
        // Two panes moving at once: which one is the page is a guess, so declining is fine.
        Case(name: "independent sidebar", required: 0, maxShift: 0.7, page: page(.article), decorate: { view, i, second, _ in
            view.pasting(sidebar, from: second ? 590 + i * 13 : 500, x: 0..<250, y: 0..<1000)
        }),
        Case(name: "video", required: 0.6, maxShift: 0.6, page: page(.article), decorate: { view, i, second, _ in
            view.pasting(photo, from: second ? 300 + i * 7 : 0, x: 600..<950, y: 250..<550)
        }),
        Case(name: "image loads mid-scroll", required: 0.5, maxShift: 0.7, page: page(.article), decorate: { view, i, second, shift in
            let y = 300 + i * 15 - (second ? shift : 0)
            return view.pasting(second ? photo : blankPhoto, x: 80..<700, y: y..<(y + 400))
        }),
    ]

    @Test(arguments: cases)
    func placesReachableFrames(_ test: Case) {
        let pages = Dictionary(uniqueKeysWithValues: Self.seeds.map { ($0, test.page($0)) })
        let height = test.size.height
        let result = Self.tally { seed, i in
            var random = SeededRandom(seed &+ UInt64(i) &* 7919)
            let shift = height / 20 + random.next(Int(Double(height) * (test.maxShift - 0.05)))
            let offset = random.next(9000 - 2 * height - 2)
            return Self.pair(test, pages[seed]!, offset: offset, shift: shift, i: i, reachable: true)
        }
        print("reach     \(test.name): \(result)")
        #expect(result.wrong == 0, "\(result)")
        #expect(Double(result.correct) >= test.required * Double(Self.seeds.count * Self.samples), "\(result)")
        if test.required > 0.9 { #expect(result.still == 0, "\(result)") }
    }

    /// Movements up to half the region, the most Auto-Scroll ever makes, have to work nearly always.
    @Test(arguments: cases.filter { $0.required >= 0.8 })
    func placesOrdinaryMovements(_ test: Case) {
        let pages = Dictionary(uniqueKeysWithValues: Self.seeds.map { ($0, test.page($0)) })
        let height = test.size.height
        let result = Self.tally { seed, i in
            var random = SeededRandom(seed &+ UInt64(i) &* 15_485_863)
            let shift = 1 + random.next(height / 2)
            return Self.pair(test, pages[seed]!, offset: random.next(9000 - 2 * height - 2), shift: shift, i: i, reachable: true)
        }
        print("ordinary  \(test.name): \(result)")
        #expect(result.wrong == 0 && result.still == 0, "\(result)")
        #expect(Double(result.correct) >= 0.98 * Double(Self.seeds.count * Self.samples), "\(result)")
    }

    @Test(arguments: cases)
    func declinesFramesThatShareNothing(_ test: Case) {
        let pages = Dictionary(uniqueKeysWithValues: Self.seeds.map { ($0, test.page($0)) })
        let height = test.size.height
        let result = Self.tally { seed, i in
            var random = SeededRandom(seed &+ UInt64(i) &* 104_729)
            return Self.pair(test, pages[seed]!, offset: random.next(4000), shift: height + random.next(2 * height), i: i, reachable: false)
        }
        print("overshoot \(test.name): \(result)")
        #expect(result.wrong == 0, "\(result)")
    }

    private static func pair(_ test: Case, _ page: Bitmap, offset: Int, shift: Int, i: Int, reachable: Bool) -> Pair {
        let height = test.size.height
        return Pair(first: test.decorate(page.viewport(at: Double(offset), height: height), i, false, shift),
                    second: test.decorate(page.viewport(at: Double(offset + shift) + test.fraction, height: height), i, true, shift),
                    shift: reachable ? shift : nil)
    }

    /// Only the sidebar scrolls; the page beside it stays put.
    @Test(arguments: [PageKind.article, .list, .code])
    func ignoresASidebarThatScrollsAlone(_ kind: PageKind) {
        let pages = Dictionary(uniqueKeysWithValues: Self.seeds.map { ($0, Self.page(kind)($0)) })
        let result = Self.tally { seed, i in
            var random = SeededRandom(seed &+ UInt64(i) &* 99_991)
            let view = pages[seed]!.viewport(at: Double(random.next(7000)), height: 1000)
            return Pair(first: view.pasting(Self.sidebar, from: 100, x: 0..<250, y: 0..<1000),
                        second: view.pasting(Self.sidebar, from: 160 + random.next(700), x: 0..<250, y: 0..<1000), shift: nil)
        }
        print("sidebar only, \(kind): \(result)")
        #expect(result.wrong == 0, "\(result)")
    }

    struct SmallCase: CustomTestStringConvertible {
        var kind: PageKind, width: Int, height: Int, fontSize: Double, required: Double
        var testDescription: String { "\(kind) \(width)x\(height)" }
    }

    /// Small regions hold too little detail to always be sure, so they may decline more.
    @Test(arguments: [
        SmallCase(kind: .article, width: 120, height: 120, fontSize: 14, required: 0.5),
        SmallCase(kind: .list, width: 120, height: 120, fontSize: 14, required: 0.2),
        SmallCase(kind: .table, width: 240, height: 240, fontSize: 14, required: 0.5),
        SmallCase(kind: .numbered, width: 240, height: 240, fontSize: 28, required: 0),
        SmallCase(kind: .list, width: 400, height: 300, fontSize: 14, required: 0.8),
        SmallCase(kind: .numbered, width: 400, height: 300, fontSize: 14, required: 0.8),
        SmallCase(kind: .article, width: 400, height: 300, fontSize: 14, required: 0.9),
        SmallCase(kind: .list, width: 800, height: 600, fontSize: 28, required: 0.8),
    ])
    func handlesSmallRegions(_ test: SmallCase) {
        let height = test.height
        let pages = Dictionary(uniqueKeysWithValues: Self.seeds.map {
            ($0, makePage(test.kind, width: test.width, height: 6000, seed: $0, fontSize: test.fontSize))
        })
        func run(_ range: Range<Int>, reachable: Bool) -> Tally {
            Self.tally { seed, i in
                var random = SeededRandom(seed &+ UInt64(i) &* 31_337)
                let offset = random.next(3500), shift = range.lowerBound + random.next(range.count)
                let page = pages[seed]!
                return Pair(first: page.viewport(at: Double(offset), height: height),
                            second: page.viewport(at: Double(offset + shift), height: height), shift: reachable ? shift : nil)
            }
        }
        let reach = run((height / 20)..<(height * 85 / 100), reachable: true), over = run(height..<(3 * height), reachable: false)
        print("small \(test.testDescription): \(reach) | overshoot \(over)")
        #expect(reach.wrong + over.wrong == 0, "\(reach) | \(over)")
        #expect(Double(reach.correct) >= test.required * Double(Self.seeds.count * Self.samples), "\(reach)")
    }
}
