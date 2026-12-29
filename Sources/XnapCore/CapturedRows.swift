import Foundation

/// Fingerprints of the rows stitched so far. After losing track, a frame showing any captured
/// part of the page can be placed again, not only one that overlaps the last frame.
struct CapturedRows {
    private var hashes: [UInt64] = []
    private var flat: [Bool] = []
    /// Built on demand: it is only needed while track is lost.
    private var anchors: RowAnchors?

    mutating func append(_ signature: FrameSignature, rows: Range<Int>) {
        hashes += signature.hashes[rows]
        flat += signature.flat[rows]
        anchors = nil
    }

    mutating func removeLast(_ count: Int) {
        hashes.removeLast(count)
        flat.removeLast(count)
        anchors = nil
    }

    /// The offset of a frame that repeats captured rows exactly, if that is beyond doubt.
    /// - Parameter rows: rows of the frame that scroll.
    mutating func locate(_ frame: FrameSignature, rows: Range<Int>, minimumOverlap: Double) -> Int? {
        let known = anchors ?? RowAnchors(hashes, flat: flat, rows: hashes.indices)
        anchors = known
        guard let offset = known.agreedOffset(with: RowAnchors(frame.hashes, flat: frame.flat, rows: rows), minimumRows: 20)
        else { return nil }

        let low = max(rows.lowerBound, -offset), high = min(rows.upperBound, hashes.count - offset)
        guard high - low >= ShiftEstimator.minimumOverlap(band: rows.count, fraction: minimumOverlap),
              ShiftEstimator.isDistinctive(frame, rows: low..<high, band: rows) else { return nil }
        var same = 0, detailed = 0
        for y in low..<high where !(frame.flat[y] && flat[y + offset]) {
            detailed += 1
            if frame.hashes[y] == hashes[y + offset] { same += 1 }
        }
        return Double(same) >= 0.95 * Double(detailed) ? offset : nil
    }
}
