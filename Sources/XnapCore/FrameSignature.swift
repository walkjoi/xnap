import Foundation

/// Per-row fingerprints of a frame for measuring how far content moved between captures:
/// exact `hashes`, `flat` rows with almost no detail, and luminance `gradients` that tolerate
/// re-rendering. Blank areas have no gradient, so they never count as evidence of a match.
/// The right edge is left out so overlay scrollbars don't interfere.
struct FrameSignature {
    /// Columns are grouped into zones that are judged separately, so a sidebar or a video
    /// can disagree with the rest of the page.
    static let zoneCount = 8
    static let binsPerZone = 8
    /// Horizontal then vertical gradients of one zone.
    static let zoneStride = 2 * binsPerZone
    static let rowStride = zoneCount * zoneStride

    let height: Int
    let hashes: [UInt64]
    let flat: [Bool]
    /// `height * rowStride` values, zone by zone.
    var gradients: [Int8]
    /// Sum of absolute gradients per row and zone; 0 where a row merely continues the one above,
    /// like the side of a box, which looks the same at any offset.
    var energy: [Int32]

    init(_ bitmap: Bitmap) {
        self = bitmap.withPixelView { FrameSignature($0) }
    }

    init(_ view: PixelView) {
        let width = view.width, height = view.height
        self.height = height

        var left = min(8, width / 20)
        var right = min(48, width / 8)
        if width - left - right < 16 { left = 0; right = 0 }
        let usable = max(1, width - left - right)
        let step = max(1, usable / 512)
        let samples = max(1, usable / step)

        let zones = Self.zoneCount, perZone = Self.binsPerZone
        let columns = zones * perZone + 1 // one more than the gradients between them
        let starts = (0..<columns).map { $0 * samples / columns }
        let ends = (0..<columns).map { max(starts[$0] + 1, ($0 + 1) * samples / columns) }

        var hashes = [UInt64](repeating: 0, count: height)
        var flat = [Bool](repeating: true, count: height)
        var gradients = [Int8](repeating: 0, count: height * Self.rowStride)
        var energy = [Int32](repeating: 0, count: height * zones)
        var luminance = [Int32](repeating: 0, count: samples)
        var current = [Int32](repeating: 0, count: columns)
        var above = [Int32](repeating: 0, count: columns)

        for y in 0..<height {
            let row = (view.base + y * view.bytesPerRow).assumingMemoryBound(to: UInt8.self)
            var hash: UInt64 = 0xcbf2_9ce4_8422_2325
            var low: Int32 = 255, high: Int32 = 0
            for i in 0..<samples {
                let p = row + (left + i * step) * 4
                let blue = Int32(p[0]), green = Int32(p[1]), red = Int32(p[2])
                let packed = UInt64((blue >> 3) | ((green >> 3) << 5) | ((red >> 3) << 10))
                hash = (hash ^ packed) &* 0x0000_0100_0000_01b3
                let value = (red * 77 + green * 150 + blue * 29) >> 8
                low = min(low, value)
                high = max(high, value)
                luminance[i] = value
            }
            hashes[y] = hash
            flat[y] = high - low < 10

            swap(&current, &above)
            for c in 0..<columns {
                var sum: Int32 = 0
                for i in starts[c]..<ends[c] { sum += luminance[i] }
                current[c] = sum / Int32(ends[c] - starts[c])
            }
            for zone in 0..<zones {
                let base = y * Self.rowStride + zone * Self.zoneStride
                var total: Int32 = 0, change: Int32 = 0
                for k in 0..<perZone {
                    let c = zone * perZone + k
                    let across = Self.gradient(current[c + 1] - current[c])
                    let down = y > 0 ? Self.gradient(current[c] - above[c]) : 0
                    gradients[base + k] = Int8(across)
                    gradients[base + perZone + k] = Int8(down)
                    total += abs(across) + abs(down)
                    change += abs(down)
                }
                energy[y * zones + zone] = change > 0 ? total : 0
            }
        }

        self.hashes = hashes
        self.flat = flat
        self.gradients = gradients
        self.energy = energy
    }

    /// 0 (same detail) to 1 (unrelated) between two rows. Blank rows are unrelated to anything.
    func difference(row a: Int, to other: FrameSignature, row b: Int) -> Double {
        var difference = 0, total = 0
        for k in 0..<Self.rowStride {
            let p = Int(gradients[a * Self.rowStride + k]), q = Int(other.gradients[b * Self.rowStride + k])
            difference += abs(p - q)
            total += abs(p) + abs(q)
        }
        return total >= 16 ? Double(difference) / Double(total) : 1
    }

    /// Differences of a single level are dithering, not detail.
    @inline(__always)
    private static func gradient(_ difference: Int32) -> Int32 {
        abs(difference) < 2 ? 0 : max(-127, min(127, difference))
    }
}
