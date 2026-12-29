import Testing
@testable import XnapCore

@Suite("CaptureRate")
struct CaptureRateTests {
    @Test func startsSlowerForLargerRegions() {
        #expect(CaptureRate(pixels: 1600 * 1800).framesPerSecond == 60)
        #expect(CaptureRate(pixels: 3456 * 2234).framesPerSecond == 30)
        #expect(CaptureRate(pixels: 5120 * 2880).framesPerSecond == 20)
    }

    @Test func slowsDownOnlyWhenFramesTakeTooLong() {
        var rate = CaptureRate(pixels: 1_000_000)
        for _ in 0..<50 { #expect(rate.record(0.005) == nil) }
        let changes = (0..<60).compactMap { _ in rate.record(0.1) }
        #expect(changes == [30, 20])
    }
}
