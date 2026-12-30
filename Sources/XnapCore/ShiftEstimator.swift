import Foundation

/// Measures how far content moved between two frames, or declines when the answer isn't
/// provable. A wrong answer corrupts the stitched image silently; a declined one only costs
/// a moment, so every step here prefers declining.
struct ShiftEstimator {
    enum Verdict: Equatable {
        case still
        /// `current[y] ≈ reference[y + dy]`, so scrolling down gives `dy > 0`.
        case moved(Int)
        /// Several offsets explain the frame about equally well, or it's unclear what moved.
        case ambiguous
        case lost
    }

    struct Estimate {
        var verdict: Verdict
        /// Most detailed rows are identical, so the offset has no sub-pixel remainder.
        var isExact = false
        /// Zones that showed the movement.
        var movingZones: Set<Int> = []
    }

    /// Minimum shared rows, as a fraction of the band.
    var minimumOverlapFraction = 0.08
    /// Highest cost accepted when plenty of rows carry detail, and when few do.
    var acceptedCost = 0.45
    var strictCost = 0.30
    var fewRows = 100
    /// A match resting on few rows may still use `acceptedCost` if it leads by this much.
    var clearLead = 0.3
    /// Another offset this close in cost makes the match ambiguous.
    var rivalMargin = 0.15
    var minimumRows = 20
    /// Share of blocks that may plainly disagree, with plenty of detailed rows and with few.
    /// An average hides them: two table rows that differ in one number are nearly identical.
    var acceptedMismatch = 0.35
    var strictMismatch = 0.12
    /// Movement narrower than this share of the width, beside content that stayed, isn't the page.
    var minimumPaneWidth = 0.36

    /// Offsets this close belong to the same peak.
    private static let peakRadius = 3
    private static let blockRows = 64
    /// Residual at which a block counts as fully different. Capping it keeps a video or a
    /// late-loading image from outvoting the rest of the page.
    private static let residualCap = 0.5
    /// Capped residual from which a block plainly disagrees.
    private static let mismatchLevel = 0.6
    private static let zones = FrameSignature.zoneCount

    static func minimumOverlap(band: Int, fraction: Double) -> Int { max(8, Int(Double(band) * fraction)) }

    /// - Parameters:
    ///   - band: rows between the bars that look fixed in this pair of frames.
    ///   - content: rows between the bars known to be fixed; judges whether the page stayed put.
    ///   - pane: zones that moved earlier in this capture; empty before the first movement.
    func estimate(from reference: FrameSignature, to current: FrameSignature, band: Range<Int>,
                  content: Range<Int>, pane: Set<Int> = []) -> Estimate {
        if reference.hashes == current.hashes { return Estimate(verdict: .still, isExact: true) }
        let minOverlap = max(24, Self.minimumOverlap(band: band.count, fraction: minimumOverlapFraction))
        guard band.count >= minOverlap * 2 else {
            // Too little left to measure a shift; at best a small change in place, like a caret.
            let settled = exactShare(reference, current, dy: 0, band: 0..<current.height) >= 0.8
            return Estimate(verdict: settled ? .still : .lost)
        }

        if let dy = anchoredShift(reference, current, band: band, minOverlap: minOverlap) {
            let moving = Set((0..<Self.zones).filter { hasDetail(reference, current, zone: $0, band: band) })
            return Estimate(verdict: .moved(dy), isExact: true, movingZones: moving)
        }

        // Which parts of the width changed?
        var moving: Set<Int> = [], still: Set<Int> = []
        for zone in 0..<Self.zones {
            let inPlace = cost(reference, current, dy: 0, band: band, step: 1, zones: [zone])
            if inPlace.rows < 4 { continue }
            if inPlace.cost <= 0.05 { still.insert(zone) } else { moving.insert(zone) }
        }
        // A table that moved by whole rows can look static but for one column of numbers.
        let unmoved = hasOddColumn(reference, current, dy: 0, band: content)
            ? Estimate(verdict: .ambiguous)
            : Estimate(verdict: .still, isExact: exactShare(reference, current, dy: 0, band: content) >= 0.5)
        if moving.isEmpty {
            // With nothing to compare, only identical rows can show that the page stayed put.
            return still.isEmpty && !unmoved.isExact ? Estimate(verdict: .lost) : unmoved
        }
        let motion = panes(reference, current, band: band)
        if pane.isEmpty {
            // Something narrow moved beside content that didn't: a sidebar, a hover effect.
            if motion.width < minimumPaneWidth {
                let whole = cost(reference, current, dy: 0, band: band, step: 1, zones: Array(0..<Self.zones))
                return whole.cost <= 0.2 ? unmoved : Estimate(verdict: .ambiguous)
            }
        } else if !still.isEmpty, moving.isDisjoint(with: pane)
                    || still.intersection(pane).count > moving.intersection(pane).count {
            return still.isDisjoint(with: pane) ? Estimate(verdict: .ambiguous) : unmoved
        }

        var a = reference, b = current
        removeStaticColumns(&a, &b, band: band)
        let zones = moving.sorted()
        let inPlace = cost(reference, current, dy: 0, band: content, step: 1, zones: zones)
        let peaks = findPeaks(a, b, band: band, zones: zones, maxShift: band.count - minOverlap)

        if inPlace.cost <= acceptedCost, (peaks.first?.cost ?? 1) >= inPlace.cost - 0.1 { return unmoved }
        guard let best = peaks.first(where: { isCredible($0, among: peaks) }) else { return Estimate(verdict: .lost) }
        let hasRival = peaks.contains {
            abs($0.dy - best.dy) > Self.peakRadius && $0.cost - best.cost < rivalMargin
                && $0.cost <= limit(rows: $0.rows) + rivalMargin
        }
        if hasRival { return Estimate(verdict: .ambiguous) }
        if best.dy == 0 { return unmoved }
        // Rows that repeat except for a number look static after a jump of whole rows, which leaves
        // only the digits to match. So little detail must match very well.
        if motion.detail < 0.2, best.cost > 0.15 { return Estimate(verdict: .ambiguous) }
        if best.rows < 2 * minimumRows, best.cost > 0.15 { return Estimate(verdict: .ambiguous) }
        if !Self.isDistinctive(b, rows: Self.overlap(band, best.dy), band: band) { return Estimate(verdict: .ambiguous) }
        if hasOddColumn(a, b, dy: best.dy, band: band) { return Estimate(verdict: .ambiguous) }
        return Estimate(verdict: .moved(best.dy),
                        isExact: exactShare(reference, current, dy: best.dy, band: band) >= 0.5,
                        movingZones: moving)
    }

    /// One narrow column disagrees almost everywhere although the others agree perfectly. That is what
    /// rows differing only in a number look like at the wrong offset: re-rendering would disturb every
    /// column, and a video only some of the rows.
    private func hasOddColumn(_ a: FrameSignature, _ b: FrameSignature, dy: Int, band: Range<Int>) -> Bool {
        let bins = FrameSignature.binsPerZone, columns = Self.zones * bins, stride = FrameSignature.rowStride
        let range = Self.overlap(band, dy)
        var compared = 0, clean = 0, detailedBlocks = 0
        var dirtyBlocks = [Int](repeating: 0, count: columns)
        var start = range.lowerBound
        while start < range.upperBound {
            let end = min(range.upperBound, start + Self.blockRows)
            var hasDetail = false
            for column in 0..<columns {
                let across = column / bins * FrameSignature.zoneStride + column % bins
                var difference = 0, total = 0
                for y in start..<end {
                    for k in [across, across + bins] {
                        let p = Int(a.gradients[(y + dy) * stride + k]), q = Int(b.gradients[y * stride + k])
                        difference += abs(p - q)
                        total += abs(p) + abs(q)
                    }
                }
                if total < 100 { continue }
                hasDetail = true
                compared += 1
                if difference * 50 <= total { clean += 1 }
                if difference * 8 >= total { dirtyBlocks[column] += 1 }
            }
            if hasDetail { detailedBlocks += 1 }
            start = end
        }
        // In place, a caret or spinner may fill the only block of a small region.
        guard dy != 0 || detailedBlocks >= 3 else { return false }
        guard clean * 3 >= compared else { return false }
        // With only a line or two to go by, one number that differs is enough to doubt it.
        let needed = dy != 0 && detailedBlocks <= 3 ? 1 : 0.85 * Double(detailedBlocks)
        return dirtyBlocks.contains { $0 > 0 && Double($0) >= needed }
    }

    /// Whether what these rows show is enough to identify them. The same line of text often occurs more
    /// than once on a page ("Read more"), so a small overlap must show more than one.
    static func isDistinctive(_ frame: FrameSignature, rows: Range<Int>, band: Range<Int>) -> Bool {
        if rows.count * 2 >= band.count { return true }
        let shortestLine = 6, tallestLine = 40, gap = 3
        var lines = 0, start = 0, last = -gap - 1
        for y in rows {
            // Smooth photos have hardly any gradients, but no two rows alike; borders are the opposite.
            let energy = frame.energy[(y * zones)..<((y + 1) * zones)].reduce(0, +)
            guard energy >= 16 || (!frame.flat[y] && y > 0 && frame.hashes[y] != frame.hashes[y - 1]) else { continue }
            if y - last > gap { start = y }
            let height = y - start + 1, previous = last - start + 1
            if height >= shortestLine, y - last > gap || previous < shortestLine { lines += 1 }
            if lines >= 2 || height >= tallestLine { return true }
            last = y
        }
        return false
    }

    // MARK: - Exact matches

    /// Fast path: rows that occur once in each frame pin the offset, provided nearly every
    /// other detailed row agrees. Rows that stayed in place don't vote.
    private func anchoredShift(_ a: FrameSignature, _ b: FrameSignature, band: Range<Int>, minOverlap: Int) -> Int? {
        let known = RowAnchors(a.hashes, flat: a.flat, rows: band.filter { a.hashes[$0] != b.hashes[$0] })
        let seen = RowAnchors(b.hashes, flat: b.flat, rows: band.filter { a.hashes[$0] != b.hashes[$0] })
        guard let dy = known.agreedOffset(with: seen, minimumRows: minimumRows),
              dy != 0, band.count - abs(dy) >= minOverlap,
              exactShare(a, b, dy: dy, band: band) >= 0.95,
              Self.isDistinctive(b, rows: Self.overlap(band, dy), band: band) else { return nil }
        return dy
    }

    /// Share of detailed overlapping rows that are identical at `dy`; 0 if there are too few to tell.
    private func exactShare(_ a: FrameSignature, _ b: FrameSignature, dy: Int, band: Range<Int>) -> Double {
        var same = 0, total = 0
        for y in Self.overlap(band, dy) where !(a.flat[y + dy] && b.flat[y]) {
            total += 1
            if a.hashes[y + dy] == b.hashes[y] { same += 1 }
        }
        return total >= minimumRows ? Double(same) / Double(total) : 0
    }

    // MARK: - Searching

    /// How well one offset explains the detail in the overlap.
    private struct Match {
        /// 0 (identical) to 1 (unrelated), averaged over blocks of rows and zones.
        var cost: Double
        /// Share of blocks that plainly disagree.
        var mismatch: Double
        /// Rows with any detail to compare.
        var rows: Int
    }

    private struct Peak {
        var dy: Int
        var match: Match
        var cost: Double { match.cost }
        var rows: Int { match.rows }
    }

    private func limit(rows: Int) -> Double { rows < fewRows ? strictCost : acceptedCost }

    private func isCredible(_ peak: Peak, among peaks: [Peak]) -> Bool {
        // Offsets with little to compare can't win, but still count as rivals.
        if peak.rows < minimumRows { return false }
        if peak.match.mismatch > (peak.rows < fewRows ? strictMismatch : acceptedMismatch) { return false }
        if peak.cost <= limit(rows: peak.rows) { return true }
        return peak.cost <= acceptedCost && !peaks.contains {
            abs($0.dy - peak.dy) > Self.peakRadius && $0.cost < peak.cost + clearLead
        }
    }

    /// The best distinct offsets, cheapest first: a coarse pass over every offset, then full resolution.
    private func findPeaks(_ a: FrameSignature, _ b: FrameSignature, band: Range<Int>, zones: [Int], maxShift: Int) -> [Peak] {
        let step = band.count > 600 ? 3 : (band.count > 300 ? 2 : 1)
        let offsets = Array(-maxShift...maxShift)
        var matches = [Match?](repeating: nil, count: offsets.count)
        // Interleaved, because small offsets compare more rows than large ones.
        let workers = min(8, ProcessInfo.processInfo.activeProcessorCount)
        matches.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let buffer = buffer // every worker writes its own elements
            DispatchQueue.concurrentPerform(iterations: workers) { worker in
                for i in stride(from: worker, to: offsets.count, by: workers) {
                    buffer[i] = cost(a, b, dy: offsets[i], band: band, step: step, zones: zones)
                }
            }
        }
        var coarse = zip(offsets, matches).compactMap { dy, match in
            match.flatMap { $0.rows >= 8 ? Peak(dy: dy, match: $0) : nil }
        }
        coarse.sort { ($0.cost, abs($0.dy), $0.dy) < ($1.cost, abs($1.dy), $1.dy) }

        var peaks: [Peak] = []
        for candidate in coarse {
            if peaks.contains(where: { abs($0.dy - candidate.dy) <= Self.peakRadius }) { continue }
            var best: Peak?
            for dy in (candidate.dy - 1)...(candidate.dy + 1) where abs(dy) <= maxShift {
                let match = cost(a, b, dy: dy, band: band, step: 1, zones: zones)
                if match.cost < best?.cost ?? .infinity { best = Peak(dy: dy, match: match) }
            }
            if let best { peaks.append(best) }
            if peaks.count == 8 { break }
        }
        return peaks.sorted { ($0.cost, abs($0.dy), $0.dy) < ($1.cost, abs($1.dy), $1.dy) }
    }

    private func cost(_ a: FrameSignature, _ b: FrameSignature, dy: Int, band: Range<Int>, step: Int,
                      zones: [Int]) -> Match {
        let range = Self.overlap(band, dy)
        guard range.count >= 24 else { return Match(cost: 1, mismatch: 1, rows: 0) }
        let zoneCount = Self.zones, zoneStride = FrameSignature.zoneStride, rowStride = FrameSignature.rowStride
        var weights = 0.0, sum = 0.0, mismatched = 0.0, detailedRows = 0

        a.gradients.withUnsafeBufferPointer { ga in b.gradients.withUnsafeBufferPointer { gb in
        a.energy.withUnsafeBufferPointer { ea in b.energy.withUnsafeBufferPointer { eb in
        zones.withUnsafeBufferPointer { zones in
        withUnsafeTemporaryAllocation(of: Int32.self, capacity: 3 * zoneCount) { totals in
            let energy = totals.baseAddress!, rows = energy + zoneCount, difference = rows + zoneCount
            var blockStart = range.lowerBound
            while blockStart < range.upperBound {
                let blockEnd = min(range.upperBound, blockStart + Self.blockRows)
                for i in 0..<(3 * zoneCount) { totals[i] = 0 }
                var y = blockStart
                while y < blockEnd {
                    let j = y + dy
                    var hasDetail = false
                    for zone in zones {
                        let e = ea[j * zoneCount + zone] &+ eb[y * zoneCount + zone]
                        if e < 16 { continue }
                        hasDetail = true
                        let pa = ga.baseAddress! + j * rowStride + zone * zoneStride
                        let pb = gb.baseAddress! + y * rowStride + zone * zoneStride
                        var d: Int32 = 0
                        for k in 0..<zoneStride { d &+= abs(Int32(pa[k]) &- Int32(pb[k])) }
                        energy[zone] &+= e
                        rows[zone] &+= 1
                        difference[zone] &+= d
                    }
                    if hasDetail { detailedRows += 1 }
                    y += step
                }
                for zone in zones where energy[zone] > 0 {
                    let weight = min(Double(rows[zone]) * Double(step), 16)
                    weights += weight
                    let residual = min(Double(difference[zone]) / Double(energy[zone]) / Self.residualCap, 1)
                    sum += weight * residual
                    if residual >= Self.mismatchLevel { mismatched += weight }
                }
                blockStart = blockEnd
            }
        } } } } } }
        guard weights > 0 else { return Match(cost: 1, mismatch: 1, rows: 0) }
        return Match(cost: sum / weights, mismatch: mismatched / weights, rows: detailedRows * step)
    }

    private func hasDetail(_ a: FrameSignature, _ b: FrameSignature, zone: Int, band: Range<Int>) -> Bool {
        var rows = 0
        for y in band where a.energy[y * Self.zones + zone] + b.energy[y * Self.zones + zone] >= 16 {
            rows += 1
            if rows >= 4 { return true }
        }
        return false
    }

    /// Difference in place and total detail of every gradient column.
    private func columnMotion(_ a: FrameSignature, _ b: FrameSignature, band: Range<Int>) -> (difference: [Int], total: [Int]) {
        let stride = FrameSignature.rowStride
        var difference = [Int](repeating: 0, count: stride), total = difference
        for y in band {
            for k in 0..<stride {
                let p = Int(a.gradients[y * stride + k]), q = Int(b.gradients[y * stride + k])
                difference[k] += abs(p - q)
                total[k] += abs(p) + abs(q)
            }
        }
        return (difference, total)
    }

    /// What changed in place, as shares of the frame's width: `width` of the pane that moved, and the
    /// columns in it that carry `detail`. Blank space belongs to the pane next to it, so a short list
    /// beside a sidebar still counts as wide.
    private func panes(_ a: FrameSignature, _ b: FrameSignature, band: Range<Int>) -> (width: Double, detail: Double) {
        let (difference, total) = columnMotion(a, b, band: band)
        let bins = FrameSignature.binsPerZone, count = Self.zones * bins
        var moved = [Bool](repeating: false, count: count), still = moved
        for k in difference.indices where total[k] >= 200 {
            let column = k / FrameSignature.zoneStride * bins + k % bins
            if Double(difference[k]) > 0.05 * Double(total[k]) { moved[column] = true } else { still[column] = true }
        }
        guard var low = moved.firstIndex(of: true), var high = moved.lastIndex(of: true) else { return (0, 0) }
        let detail = Double(moved.count { $0 }) / Double(count)
        while low > 0, !still[low - 1] { low -= 1 }
        while high < count - 1, !still[high + 1] { high += 1 }
        return (Double(high - low + 1) / Double(count), detail)
    }

    /// Drops columns that have detail but didn't move, such as the edge of a sidebar inside a zone.
    private func removeStaticColumns(_ a: inout FrameSignature, _ b: inout FrameSignature, band: Range<Int>) {
        let stride = FrameSignature.rowStride
        let (difference, total) = columnMotion(a, b, band: band)
        let bins = FrameSignature.binsPerZone, columns = Self.zones * bins
        func position(_ column: Int) -> Int { column / bins * FrameSignature.zoneStride + column % bins }
        let still = (0..<columns).filter { column in
            [position(column), position(column) + bins].contains {
                total[$0] >= 20 && Double(difference[$0]) <= 0.05 * Double(total[$0])
            }
        }
        // Take the blank columns beside them too, and the first one after: it blends both sides.
        var reach = Set(still)
        for start in still {
            for direction in [-1, 1] {
                var column = start + direction
                while (0..<columns).contains(column), total[position(column) + bins] < 20 {
                    reach.insert(column)
                    column += direction
                }
                reach.insert(column)
            }
        }
        let fixed = reach.filter { (0..<columns).contains($0) }
            .flatMap { [position($0), position($0) + bins] }
        for y in fixed.isEmpty ? 0..<0 : band {
            for k in fixed {
                let i = y * stride + k, zone = y * Self.zones + k / FrameSignature.zoneStride
                a.energy[zone] = max(0, a.energy[zone] - abs(Int32(a.gradients[i])))
                b.energy[zone] = max(0, b.energy[zone] - abs(Int32(b.gradients[i])))
                a.gradients[i] = 0
                b.gradients[i] = 0
            }
        }
    }

    /// Rows `y` of the current frame whose counterpart `y + dy` is inside the band too.
    private static func overlap(_ band: Range<Int>, _ dy: Int) -> Range<Int> {
        let low = max(band.lowerBound, band.lowerBound - dy)
        return low..<max(low, min(band.upperBound, band.upperBound - dy))
    }
}

/// Detailed rows that occur exactly once, by hash.
struct RowAnchors {
    private var rows: [UInt64: Int] = [:]

    init(_ hashes: [UInt64], flat: [Bool], rows candidates: some Collection<Int>) {
        rows.reserveCapacity(candidates.count)
        for y in candidates where !flat[y] { rows[hashes[y]] = rows[hashes[y]] == nil ? y : -1 }
    }

    /// The offset at least 80% of the shared rows agree on.
    func agreedOffset(with other: RowAnchors, minimumRows: Int) -> Int? {
        var votes: [Int: Int] = [:], total = 0
        for (hash, y) in other.rows where y >= 0 {
            guard let j = rows[hash], j >= 0 else { continue }
            votes[j - y, default: 0] += 1
            total += 1
        }
        guard let best = votes.max(by: { ($0.value, -abs($0.key), $0.key) < ($1.value, -abs($1.key), $1.key) }),
              best.value >= minimumRows, Double(best.value) >= 0.8 * Double(total) else { return nil }
        return best.key
    }
}
