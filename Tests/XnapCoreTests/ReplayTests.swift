import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import XnapCore

private let replayFolder = ProcessInfo.processInfo.environment["XNAP_REPLAY_DIR"]

/// Stitches frames recorded from a real app (see `FrameRecorder`) and leaves `stitched.png` beside
/// them. There's no reference to compare with, so look at the image.
@Suite("Replay", .enabled(if: replayFolder != nil, "set XNAP_REPLAY_DIR to a folder of recorded frames"))
struct ReplayTests {
    @Test func stitchesRecordedFrames() throws {
        let folder = URL(fileURLWithPath: try #require(replayFolder))
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "png" && $0.lastPathComponent != "stitched.png" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let stitcher = ScrollStitcher()
        for file in files {
            let source = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
            let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            print("replay \(file.lastPathComponent): \(stitcher.add(try #require(Bitmap(cgImage: image)))) at \(stitcher.currentOffset)")
        }
        let output = folder.appendingPathComponent("stitched.png") as CFURL
        let destination = try #require(CGImageDestinationCreateWithURL(output, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(stitcher.takeImage()), nil)
        #expect(CGImageDestinationFinalize(destination))
    }
}
