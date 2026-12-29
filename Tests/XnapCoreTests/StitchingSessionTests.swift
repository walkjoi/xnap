import Foundation
import Testing
@testable import XnapCore

#if DEBUG
private let isOptimized = false
#else
private let isOptimized = true
#endif

/// Whole captures: the finished image must equal the page it was scrolled over.
@Suite("StitchingSession", .enabled(if: isOptimized, "run with `make verify`"))
struct StitchingSessionTests {
    static let height = 1000

    @discardableResult
    private func scroll(_ stitcher: ScrollStitcher, _ page: Bitmap, through offsets: [Int]) -> [ScrollStitcher.Outcome] {
        offsets.map { stitcher.add(page.viewport(at: Double($0), height: Self.height)) }
    }

    @Test(arguments: [PageKind.article, .list, .cards, .code, .table, .numbered, .log, .photo], [UInt64(8101), 8102, 8103])
    func reproducesThePageAfterAnUnevenScroll(_ kind: PageKind, _ seed: UInt64) {
        let page = makePage(kind, width: 1000, height: 9000, seed: seed)
        var random = SeededRandom(seed), offsets = [0]
        // Mostly small steps, some large, some back up, as with a trackpad.
        while offsets.last! < 7000 {
            let step = random.next(6) == 0 ? -random.next(200) : 1 + random.next(random.next(4) == 0 ? 600 : 120)
            offsets.append(min(8000, max(0, offsets.last! + step)))
        }
        let stitcher = ScrollStitcher()
        scroll(stitcher, page, through: offsets)
        #expect(stitcher.currentOffset == offsets.last!)
        #expect(stitcher.makeBitmap() == page.rows(0..<(offsets.max()! + Self.height)))
    }

    /// Jumps too far now and then, and only comes part of the way back.
    @Test(arguments: [PageKind.article, .list, .cards, .table, .numbered], [UInt64(8201), 8202, 8203])
    func survivesOvershooting(_ kind: PageKind, _ seed: UInt64) {
        let page = makePage(kind, width: 1000, height: 9000, seed: seed)
        var random = SeededRandom(seed), matched = [0], offset = 0
        let stitcher = ScrollStitcher()
        scroll(stitcher, page, through: [0])
        while offset < 4500 {
            let beyond = offset + Self.height + 50 + random.next(1500)
            scroll(stitcher, page, through: [beyond, beyond + 40])
            offset += 100 + random.next(400)
            scroll(stitcher, page, through: [offset])
            matched.append(offset)
        }
        #expect(stitcher.makeBitmap() == page.rows(0..<(matched.max()! + Self.height)))
    }

    /// Moving by fractions of a pixel must not add up to missing rows.
    @Test(arguments: [PageKind.article, .list, .photo, .sparse], [0.2, 0.5, 1.4, 2.5])
    func slowScrollingDoesNotDrift(_ kind: PageKind, _ speed: Double) {
        let page = makePage(kind, width: 1000, height: 9000, seed: 8301)
        let stitcher = ScrollStitcher()
        var offset = 300.0
        stitcher.add(page.viewport(at: offset, height: Self.height))
        for _ in 0..<60 {
            offset += speed
            stitcher.add(page.viewport(at: offset, height: Self.height))
        }
        offset = offset.rounded()
        for _ in 0..<4 {
            stitcher.add(page.viewport(at: offset, height: Self.height))
            offset += 100
        }
        let expected = Int(offset) - 100 - 300
        print("drift \(kind) \(speed): \(stitcher.currentOffset) of \(expected)")
        #expect(abs(stitcher.currentOffset - expected) <= 1)
    }

    /// Content that changes in place while the page rests becomes part of the reference.
    @Test func followsContentThatChangesInPlace() {
        let page = makePage(.article, width: 1000, height: 9000, seed: 8401)
        let photo = makePage(.photo, width: 1000, height: 1000, seed: 8402)
        let changed = page.pasting(photo, x: 100..<800, y: 500..<800)
        let stitcher = ScrollStitcher()
        scroll(stitcher, page, through: [0])
        #expect(scroll(stitcher, changed, through: [0]) == [.unchanged])
        scroll(stitcher, changed, through: [150, 400, 900, 1500])
        #expect(stitcher.currentOffset == 1500)
    }
}
