#if DEBUG
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XnapCore

/// Saves the frames of a scrolling capture, to replay them in `ReplayTests`. Debug builds only,
/// and only with `XNAP_RECORD_FRAMES=1`: the frames show whatever was on screen.
final class FrameRecorder: @unchecked Sendable {
    private static let maximumFrames = 600
    private let folder: URL
    private let queue = DispatchQueue(label: "app.xnap.recorder", qos: .utility)
    private var count = 0

    init?() {
        guard ProcessInfo.processInfo.environment["XNAP_RECORD_FRAMES"] == "1",
              let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first else { return nil }
        folder = pictures.appendingPathComponent("Xnap/Frames \(Int(Date().timeIntervalSince1970))")
        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) } catch { return nil }
    }

    /// Call from one queue.
    func record(_ frame: PixelView) {
        guard count < Self.maximumFrames else { return }
        count += 1
        let bitmap = frame.rows(0..<frame.height)
        let url = folder.appendingPathComponent(String(format: "%04d.png", count))
        queue.async {
            guard let image = bitmap.makeCGImage(),
                  let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(destination, image, nil)
            CGImageDestinationFinalize(destination)
        }
    }
}
#endif
