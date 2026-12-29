import AppKit
@testable import XnapCore

struct SeededRandom {
    var state: UInt64
    init(_ seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 &+ 1; for _ in 0..<4 { _ = next(9) } }
    mutating func next(_ bound: Int) -> Int {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Int(state >> 33) % bound
    }
}

/// Generated pages with real text rendering, covering layouts that are easy and hard to stitch.
enum PageKind: String, CaseIterable {
    case article, list, cards, code, table, numbered, log, photo, sparse, identical
}

func makePage(_ kind: PageKind, width: Int, height: Int, seed: UInt64, dark: Bool = false, fontSize: Double = 28) -> Bitmap {
    var random = SeededRandom(seed)
    if kind == .photo { return makePhoto(width: width, height: height, seed: seed) }
    let vocabulary = """
        river quantum maple ledger orbit cedar signal harbor velvet matrix copper lantern bridge summit pixel \
        thread garden meadow cobalt ember prism tundra walnut zephyr anchor beacon cipher drift echo fable
        """.split(separator: " ").map(String.init)
    func words(_ count: Int, _ separator: String = " ") -> String {
        (0..<count).map { _ in vocabulary[random.next(vocabulary.count)] }.joined(separator: separator)
    }

    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                            space: Bitmap.colorSpace, bitmapInfo: Bitmap.bitmapInfo)!
    context.setFillColor(gray: dark ? 0.11 : 1, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)

    let color = NSColor(white: dark ? 0.86 : 0.15, alpha: 1)
    let isMono = kind == .code || kind == .log
    let font = isMono ? NSFont.monospacedSystemFont(ofSize: fontSize * 0.85, weight: .regular) : .systemFont(ofSize: fontSize)
    let lineHeight: Double = switch kind {
        case .article: 1.6
        case .code, .log: 1.4
        case .table: 2.1
        case .numbered: 3
        case .cards: 6.5
        case .sparse: 20
        default: 4
    }
    let step = (lineHeight * fontSize).rounded()
    let margin = width > 600 ? 60.0 : 10.0
    var y = fontSize * 2, row = 0
    while y < Double(height) - step - 10 {
        row += 1
        var x = margin
        func draw(_ text: String, at x: Double) {
            NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
                .draw(at: CGPoint(x: x, y: Double(height) - y - fontSize * 1.2))
        }
        switch kind {
        case .article: if row % 7 != 0 { draw(words(max(2, Int(Double(width) / (fontSize * 3.1)))), at: x) }
        case .code:
            x += Double(random.next(4)) * fontSize * 2
            draw(words(1 + random.next(5), "."), at: x)
        case .table:
            draw("Widget assembly", at: x)
            draw("Active", at: Double(width) * 0.45)
            draw("$\(100 + random.next(900)).00", at: Double(width) * 0.7)
            context.setFillColor(gray: 0.75, alpha: 1)
            context.fill(CGRect(x: x, y: (Double(height) - y - step + fontSize * 0.4).rounded(), width: Double(width) - 2 * x, height: 2))
        case .numbered: draw("Untitled item \(1000 + row)", at: x)
        case .log: draw(String(format: "12:%02d:%02d INFO  worker heartbeat ok id=%d", (row / 60) % 60, row % 60, 40000 + row * 7), at: x)
        case .identical: draw("Untitled item", at: x)
        case .cards:
            draw(words(2 + random.next(4)), at: x + 10)
            context.setStrokeColor(gray: 0.7, alpha: 1)
            context.stroke(CGRect(x: x - 5, y: (Double(height) - y - step * 0.8).rounded(), width: Double(width) - 2 * x, height: (step * 0.85).rounded()), width: 2)
        default: draw(words(2 + random.next(4)), at: x)
        }
        y += step
    }
    return Bitmap(cgImage: context.makeImage()!)!
}

private func makePhoto(width: Int, height: Int, seed: UInt64) -> Bitmap {
    var random = SeededRandom(seed)
    let waves = (0..<6).map { _ in
        (phase: Double(random.next(628)) / 100, x: Double(random.next(100)) / 5000 + 0.002, y: Double(random.next(100)) / 5000 + 0.002)
    }
    var bitmap = Bitmap(width: width, height: height)
    bitmap.pixels.withUnsafeMutableBufferPointer { p in
        for y in 0..<height {
            for x in 0..<width {
                var v = 0.0
                for w in waves { v += sin(w.phase + w.x * Double(x) + w.y * Double(y)) }
                let level = UInt8(max(0, min(255, 128 + v * 20))), i = (y * width + x) * 4
                p[i] = level; p[i + 1] = UInt8(Int(level) * 9 / 10); p[i + 2] = UInt8(min(255, Int(level) + 12)); p[i + 3] = 255
            }
        }
    }
    return bitmap
}

extension Bitmap {
    /// The page as seen at a fractional scroll offset (rows blended, as a compositor would).
    func viewport(at offset: Double, height: Int) -> Bitmap {
        let whole = Int(offset), part = Int((offset - Double(whole)) * 256)
        var result = rows(whole..<(whole + height))
        if part == 0 { return result }
        let next = rows((whole + 1)..<(whole + 1 + height))
        result.pixels.withUnsafeMutableBufferPointer { p in
            next.pixels.withUnsafeBufferPointer { q in
                for i in 0..<p.count { p[i] = UInt8((Int(p[i]) * (256 - part) + Int(q[i]) * part) >> 8) }
            }
        }
        return result
    }

    /// Copies a block of `source` on top; rows that fall outside are clipped.
    func pasting(_ source: Bitmap, from sourceY: Int = 0, x: Range<Int>, y: Range<Int>) -> Bitmap {
        var result = self
        for row in y.clamped(to: 0..<height) {
            let to = (row * width + x.lowerBound) * 4
            let from = ((sourceY + row - y.lowerBound) * source.width + x.lowerBound) * 4
            result.pixels.replaceSubrange(to..<(to + x.count * 4), with: source.pixels[from..<(from + x.count * 4)])
        }
        return result
    }
}
