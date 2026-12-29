import CoreGraphics
import Foundation

/// Builds one tall image out of successive captures of a scrolling region. Each frame's
/// offset from the previous one is measured and only newly revealed rows are appended;
/// sticky headers and footers are detected at the first movement and kept once.
public final class ScrollStitcher {
    public struct Configuration: Sendable {
        /// Hard limit on the height of the result, in pixels.
        public var maxOutputHeight: Int
        /// Minimum shared rows between consecutive frames, as a fraction of the scrolling band.
        public var minimumOverlapFraction: Double
        /// Fixed header/footer are each capped to this fraction of the frame height.
        public var maxFixedFraction: Double

        public init(maxOutputHeight: Int = 30_000,
                    minimumOverlapFraction: Double = 0.08,
                    maxFixedFraction: Double = 0.4) {
            self.maxOutputHeight = maxOutputHeight
            self.minimumOverlapFraction = minimumOverlapFraction
            self.maxFixedFraction = maxFixedFraction
        }
    }

    public enum Outcome: Equatable, Sendable {
        /// First frame accepted.
        case started
        /// Nothing moved (the frame may still have changed in place, e.g. a hover effect).
        case unchanged
        /// Content moved by `delta` pixels (positive = scrolled down); `appended` new rows were added.
        case scrolled(delta: Int, appended: Int)
        /// No overlap with the previous frame: it scrolled too far in one go.
        case lostTrack
        /// The frame fits in several places (e.g. identical rows), so nothing was added.
        case ambiguous
        /// Frame size differs from the first frame; ignored.
        case sizeMismatch
        /// The height limit was reached; later frames are ignored.
        case limitReached
    }

    public let configuration: Configuration

    public private(set) var frameWidth = 0
    public private(set) var frameHeight = 0
    /// Current height of the stitched result in pixels.
    public private(set) var outputHeight = 0
    /// Number of frames that contributed a successful match.
    public private(set) var matchedFrames = 0
    /// Current scroll position relative to the first frame.
    public private(set) var currentOffset = 0
    public private(set) var fixedTop: Int?
    public private(set) var fixedBottom: Int?
    public var hasContent: Bool { !slices.isEmpty }

    /// A frame whose position is known, for measuring later frames against.
    private struct Reference {
        var signature: FrameSignature
        var offset: Int
    }

    private let estimator: ShiftEstimator
    /// Offsets are whole pixels, so measuring against every previous frame would add up rounding
    /// errors when content moves by fractions. `keyframe` is only replaced when the offset is
    /// exact, or after a quarter frame of movement.
    private var keyframe: Reference?
    private var latest: Reference?
    /// Zones of the width that scroll, known after the first movement.
    private var pane: Set<Int> = []
    private var slices: [Bitmap] = []
    private var committedEnd = 0
    private var maxOffset = 0
    private var footer: Bitmap?
    private var limitHit = false

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
        var estimator = ShiftEstimator()
        estimator.minimumOverlapFraction = configuration.minimumOverlapFraction
        self.estimator = estimator
    }

    // MARK: - Feeding frames

    @discardableResult
    public func add(_ frame: Bitmap) -> Outcome {
        frame.withPixelView { add($0) }
    }

    /// Copies only the rows it keeps, so `frame` may borrow a capture buffer.
    @discardableResult
    public func add(_ frame: PixelView) -> Outcome {
        if limitHit { return .limitReached }

        guard let keyframe, let latest else {
            guard frame.width > 0, frame.height > 0 else { return .sizeMismatch }
            frameWidth = frame.width
            frameHeight = frame.height
            let start = Reference(signature: FrameSignature(frame), offset: 0)
            keyframe = start
            latest = start
            let rows = min(frame.height, configuration.maxOutputHeight)
            slices = [frame.rows(0..<rows)]
            committedEnd = rows
            outputHeight = rows
            matchedFrames = 1
            return .started
        }
        guard frame.width == frameWidth, frame.height == frameHeight else { return .sizeMismatch }

        let current = FrameSignature(frame)
        // Fast scrolling can leave the keyframe behind while the latest frame still overlaps.
        var references = [keyframe]
        if latest.offset != keyframe.offset { references.append(latest) }
        var isAmbiguous = false
        for reference in references {
            let (top, bottom) = fixedRows(reference.signature, current)
            let estimate = estimator.estimate(from: reference.signature, to: current,
                                              band: top..<(frameHeight - bottom),
                                              content: (fixedTop ?? 0)..<(frameHeight - (fixedBottom ?? 0)), pane: pane)
            switch estimate.verdict {
            case .still:
                return accept(current, frame, offset: reference.offset, isExact: estimate.isExact, top: top, bottom: bottom)
            case .moved(let dy):
                if pane.isEmpty { pane = estimate.movingZones }
                return accept(current, frame, offset: reference.offset + dy, isExact: estimate.isExact, top: top, bottom: bottom)
            case .ambiguous:
                isAmbiguous = true
            case .lost:
                break
            }
        }
        return isAmbiguous ? .ambiguous : .lostTrack
    }

    private func fixedRows(_ a: FrameSignature, _ b: FrameSignature) -> (top: Int, bottom: Int) {
        let maxFixed = Int(Double(frameHeight) * configuration.maxFixedFraction)
        return (fixedTop ?? min(maxFixed, leadingEqualRows(a, b)),
                fixedBottom ?? min(maxFixed, trailingEqualRows(a, b)))
    }

    private func accept(_ signature: FrameSignature, _ frame: PixelView, offset: Int, isExact: Bool,
                        top: Int, bottom: Int) -> Outcome {
        let reference = Reference(signature: signature, offset: offset)
        latest = reference
        if isExact || abs(offset - keyframe!.offset) >= frameHeight / 4 { keyframe = reference }
        if offset == currentOffset { return .unchanged }
        return apply(offset: offset, frame: frame, top: top, bottom: bottom)
    }

    private func apply(offset newOffset: Int, frame: PixelView, top: Int, bottom: Int) -> Outcome {
        let h = frameHeight
        let dy = newOffset - currentOffset

        if fixedTop == nil {
            // First real movement: the fixed header/footer are now known. The first frame's
            // footer rows are provisional content, so trim them and keep them as the footer.
            fixedTop = top
            fixedBottom = bottom
            if bottom > 0, let first = slices.first, slices.count == 1, first.height == h {
                footer = first.rows((h - bottom)..<h)
                slices[0] = first.rows(0..<(h - bottom))
                committedEnd = h - bottom
            }
        }

        var appended = 0
        let bandBottom = newOffset + h - bottom
        if bandBottom > committedEnd {
            let start = max(top, committedEnd - newOffset)
            var end = h - bottom
            let room = configuration.maxOutputHeight - committedEnd - bottom
            if end - start > room {
                end = start + max(0, room)
                limitHit = true
            }
            if end > start {
                slices.append(frame.rows(start..<end))
                appended = end - start
                committedEnd += appended
            }
        }
        if newOffset >= maxOffset {
            maxOffset = newOffset
            footer = bottom > 0 ? frame.rows((h - bottom)..<h) : nil
        }

        currentOffset = newOffset
        matchedFrames += 1
        outputHeight = committedEnd + (footer?.height ?? 0)
        return limitHit ? .limitReached : .scrolled(delta: dy, appended: appended)
    }

    // MARK: - Output

    public func makeBitmap() -> Bitmap? {
        guard !slices.isEmpty else { return nil }
        return Bitmap.stack(slices + (footer.map { [$0] } ?? []))
    }

    /// The finished image. Consumes the stitcher, releasing slices as it copies them, so call it once.
    public func takeImage() -> CGImage? {
        guard !slices.isEmpty else { return nil }
        if let footer { slices.append(footer) }
        footer = nil
        return Bitmap.stackedImage(consuming: &slices)
    }

    /// A small nearest-neighbour preview of the bottom of the stitched result.
    public func makeTailPreview(width previewWidth: Int, height previewHeight: Int) -> CGImage? {
        guard !slices.isEmpty, previewWidth > 0, previewHeight > 0, frameWidth > 0 else { return nil }
        let parts = slices + (footer.map { [$0] } ?? [])
        let total = parts.reduce(0) { $0 + $1.height }
        let scale = Double(frameWidth) / Double(previewWidth)
        let sourceRows = min(total, Int(Double(previewHeight) * scale))
        let outHeight = max(1, Int(Double(sourceRows) / scale))
        let tailStart = total - sourceRows

        // Row start offsets of each part within the full result.
        var starts: [Int] = []
        var acc = 0
        for p in parts { starts.append(acc); acc += p.height }

        var out = [UInt8](repeating: 0, count: previewWidth * outHeight * 4)
        var partIndex = 0
        for py in 0..<outHeight {
            let docRow = min(total - 1, tailStart + Int(Double(py) * scale))
            while partIndex + 1 < parts.count && starts[partIndex + 1] <= docRow { partIndex += 1 }
            let part = parts[partIndex]
            let rowBase = (docRow - starts[partIndex]) * part.bytesPerRow
            for px in 0..<previewWidth {
                let sx = min(frameWidth - 1, Int(Double(px) * scale))
                let s = rowBase + sx * 4, d = (py * previewWidth + px) * 4
                out[d] = part.pixels[s]; out[d + 1] = part.pixels[s + 1]
                out[d + 2] = part.pixels[s + 2]; out[d + 3] = part.pixels[s + 3]
            }
        }
        return Bitmap(width: previewWidth, height: outHeight, pixels: out).makeCGImage()
    }

    // MARK: - Matching

    private func leadingEqualRows(_ a: FrameSignature, _ b: FrameSignature) -> Int {
        var y = 0
        while y < a.height && a.hashes[y] == b.hashes[y] { y += 1 }
        return y
    }

    private func trailingEqualRows(_ a: FrameSignature, _ b: FrameSignature) -> Int {
        var n = 0
        while n < a.height && a.hashes[a.height - 1 - n] == b.hashes[b.height - 1 - n] { n += 1 }
        return n
    }
}
