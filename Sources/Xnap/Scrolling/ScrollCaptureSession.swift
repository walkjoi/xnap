import AppKit
import Carbon.HIToolbox
import CoreMedia
import XnapCore

/// One scrolling capture, from the selected region to the stitched image.
@MainActor
final class ScrollCaptureSession {
    private(set) static var current: ScrollCaptureSession?

    private static let escapeHotKey: UInt32 = 900
    private static let returnHotKey: UInt32 = 901

    /// Only the selection's geometry: holding the selection would pin its display snapshot.
    private let screen: NSScreen
    private let region: CGRect
    private let scale: CGFloat
    private let completion: (CGImage?) -> Void
    private let model: ScrollHUDModel
    private let hud: ScrollHUDPanel
    private let highlight: RegionHighlightWindow
    private var pipeline: StitchingPipeline!
    private var stream: ScrollFrameStream!
    private var autoScrollTask: Task<Void, Never>?
    private var autoScroll: AutoScrollController?
    private var latestOffset = 0
    private var bandHeight: Int
    /// Waits before warning that frames can't be placed, as single ones often are.
    private var warningTask: Task<Void, Never>?
    private var isOver = false

    static var isRunning: Bool { current != nil }

    static func start(selection: CaptureSelection, destination: CaptureDestination,
                      completion: @escaping (CGImage?) -> Void) {
        let session = ScrollCaptureSession(selection: selection, destination: destination, completion: completion)
        current = session
        Task { await session.begin() }
    }

    /// Pressing the scrolling shortcut again while capturing finishes the capture.
    static func finishCurrent() { current?.finish() }

    private init(selection: CaptureSelection, destination: CaptureDestination,
                 completion: @escaping (CGImage?) -> Void) {
        screen = selection.screen
        region = selection.rect
        scale = selection.scale
        self.completion = completion
        bandHeight = Int(region.height * scale)
        model = ScrollHUDModel(savesToFile: destination == .file)
        model.scale = scale
        hud = ScrollHUDPanel(model: model)
        highlight = RegionHighlightWindow(screen: screen, region: region)

        pipeline = StitchingPipeline(maxHeight: Preferences.shared.scrollMaxHeight,
                                     framePixels: Int(region.width * scale) * bandHeight) { [weak self] progress in
            self?.handle(progress)
        }
        let pipeline = self.pipeline!
        stream = ScrollFrameStream(queue: pipeline.queue) { frame, time in
            pipeline.process(frame, capturedAt: time)
        }
        stream.onStop = { [weak self] error in
            Task { @MainActor in
                guard let self, !self.isOver else { return }
                self.model.say("Capture stopped: \(error.localizedDescription)", .warning)
                self.finish()
            }
        }

        model.onDone = { [weak self] in self?.finish() }
        model.onCancel = { [weak self] in self?.cancel() }
        model.onAutoScroll = { [weak self] in self?.toggleAutoScroll() }
    }

    private func begin() async {
        highlight.orderFrontRegardless()
        hud.position(near: screen.globalRect(fromLocal: region), on: screen)
        hud.orderFrontRegardless()

        HotKeyCenter.shared.register(id: Self.escapeHotKey, shortcut: Shortcut(keyCode: kVK_Escape, modifiers: [])) {
            [weak self] in self?.cancel()
        }
        HotKeyCenter.shared.register(id: Self.returnHotKey, shortcut: Shortcut(keyCode: kVK_Return, modifiers: [])) {
            [weak self] in self?.finish()
        }

        do {
            let content = try await ScreenCapture.shareableContent()
            guard let display = content.displays.first(where: { $0.displayID == screen.displayID }) else {
                throw ScreenCapture.CaptureError.noDisplay
            }
            // ⎋ and ⏎ are live already, so the session may have ended in the meantime.
            guard !isOver else { return }
            try await stream.start(filter: ScreenCapture.filter(for: display, in: content),
                                   sourceRect: region, scale: scale, framesPerSecond: pipeline.initialRate)
            // Ended while the stream was starting, before `cancel` could stop it.
            if isOver { await stream.stop() }
        } catch {
            guard !isOver else { return }
            isOver = true
            Toast.show("Scrolling capture failed: \(error.localizedDescription)",
                       symbol: "exclamationmark.triangle.fill", isError: true)
            tearDown()
            completion(nil)
        }
    }

    // MARK: Progress

    private func handle(_ progress: StitchingPipeline.Progress) {
        guard !isOver || model.isFinishing else { return }
        model.heightPixels = progress.height
        if let preview = progress.preview { model.preview = preview }
        if let rate = progress.slowerRate { stream.setFrameRate(rate) }
        latestOffset = progress.offset
        bandHeight = progress.bandHeight
        switch progress.outcome {
        case .lostTrack:
            warnSoon("Scrolled too far at once — scroll back up a little.")
        case .ambiguous:
            warnSoon("Can't tell how far this moved — scroll back up a little, then go slower.")
        case .scrolled:
            framePlaced(clearsAnyWarning: true)
        case .unchanged:
            framePlaced(clearsAnyWarning: false)
        case .limitReached:
            model.say("Maximum height reached (\(Preferences.shared.scrollMaxHeight.formatted()) px).", .warning)
            finish()
        case .sizeMismatch:
            model.say("The capture area changed size — press Done to keep what's captured.", .warning)
        case .started:
            break
        }

        let isPlaced = progress.outcome != .lostTrack && progress.outcome != .ambiguous
        autoScroll?.bandHeight = bandHeight
        autoScroll?.frame(offset: latestOffset, isPlaced: isPlaced, at: progress.capturedAt)
    }

    /// Warns unless a frame can be placed again within a moment. A timer, because a page at rest
    /// sends no further frames. Auto-scroll goes back by itself, so it needs no warning.
    private func warnSoon(_ message: String) {
        guard warningTask == nil, autoScroll == nil else { return }
        warningTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, !Task.isCancelled, !self.isOver, self.autoScroll == nil else { return }
            self.model.say(message, .warning)
        }
    }

    private func framePlaced(clearsAnyWarning: Bool) {
        let wasLost = warningTask != nil
        warningTask?.cancel()
        warningTask = nil
        if model.tone == .warning, wasLost || clearsAnyWarning { model.say(defaultMessage) }
    }

    private var defaultMessage: String {
        model.isAutoScrolling
            ? "Auto-scrolling… move the pointer away to pause."
            : "Scroll down slowly. Press ⏎ when done, ⎋ to cancel."
    }

    // MARK: Auto-scroll

    private func toggleAutoScroll() {
        if autoScrollTask != nil {
            stopAutoScroll("Auto-scroll stopped. Keep scrolling manually or press Done.")
            return
        }
        guard AutoScroll.hasPermission else {
            AutoScroll.requestPermission()
            model.say("Auto-Scroll needs Accessibility access: System Settings › Privacy & Security › Accessibility.", .warning)
            return
        }
        let region = screen.quartzRect(fromLocal: self.region)
        let pointer = CGEvent(source: nil)?.location ?? .zero
        if !region.contains(pointer) {
            CGWarpMouseCursorPosition(CGPoint(x: region.midX, y: region.midY))
            CGAssociateMouseAndMouseCursorPosition(1)
        }
        warningTask?.cancel()
        warningTask = nil
        model.isAutoScrolling = true
        model.say(defaultMessage, .busy)
        autoScrollTask = Task { [weak self] in await self?.runAutoScroll(in: region) }
    }

    private func stopAutoScroll(_ message: String?) {
        autoScrollTask?.cancel()
        autoScrollTask = nil
        autoScroll = nil
        model.isAutoScrolling = false
        if let message { model.say(message, .warning) }
    }

    private func runAutoScroll(in region: CGRect) async {
        let speed = Preferences.shared.autoScrollSpeed
        autoScroll = AutoScrollController(configuration: .init(stepFraction: speed.stepFraction, pause: speed.pause),
                                          bandHeight: bandHeight, offset: latestOffset)
        try? await Task.sleep(for: .milliseconds(150))

        while !Task.isCancelled && !isOver {
            guard let pointer = CGEvent(source: nil)?.location,
                  region.insetBy(dx: -2, dy: -2).contains(pointer) else {
                stopAutoScroll("Auto-scroll paused — the pointer left the capture area.")
                return
            }
            // The clock that frames are stamped with.
            switch autoScroll?.tick(at: CMClockGetTime(CMClockGetHostTimeClock()).seconds) {
            case .scroll(let points):
                await post(points, at: pointer)
            case .stop(.reachedEnd):
                model.say("Reached the end.", .busy)
                finish()
                return
            case .stop(.notScrolling):
                stopAutoScroll("Nothing scrolls here. Try scrolling by hand, or select another area.")
                return
            case .stop(.lostTrack):
                stopAutoScroll("Auto-scroll can't follow this page. Scroll back up a little and continue by hand.")
                return
            case .wait, nil:
                try? await Task.sleep(for: .milliseconds(15))
            }
        }
    }

    /// Several small events read as a smooth trackpad scroll to most apps.
    private func post(_ points: Int, at pointer: CGPoint) async {
        var remaining = points
        for piecesLeft in stride(from: 4, to: 0, by: -1) {
            let piece = remaining / piecesLeft
            remaining -= piece
            if piece != 0 { AutoScroll.post(deltaY: Int32(clamping: -piece), at: pointer) }
            try? await Task.sleep(for: .milliseconds(12))
        }
    }

    // MARK: Ending

    func finish() {
        guard !isOver else { return }
        isOver = true
        stopAutoScroll(nil)
        model.isFinishing = true
        model.say("Stitching…", .busy)
        Task {
            await stream.stop()
            pipeline.finish { image in
                self.tearDown()
                self.completion(image)
            }
        }
    }

    func cancel() {
        guard !isOver else { return }
        isOver = true
        stopAutoScroll(nil)
        Task {
            await stream.stop()
            tearDown()
            completion(nil)
        }
    }

    private func tearDown() {
        warningTask?.cancel()
        HotKeyCenter.shared.unregister(id: Self.escapeHotKey)
        HotKeyCenter.shared.unregister(id: Self.returnHotKey)
        hud.orderOut(nil)
        highlight.orderOut(nil)
        if ScrollCaptureSession.current === self { ScrollCaptureSession.current = nil }
    }
}
