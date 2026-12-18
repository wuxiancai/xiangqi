import CoreMedia
import CoreGraphics
import CoreVideo
import Foundation
@preconcurrency import ScreenCaptureKit

public enum JJVisualWindowCaptureError: Error, LocalizedError {
    case screenCapturePermissionRequired
    case windowNotFound(String)
    case invalidPixelBuffer
    case streamUnavailable
    case inputTargetUnavailable(String)
    case freshWindowFrameUnavailable

    public var errorDescription: String? {
        switch self {
        case .screenCapturePermissionRequired: "需要 macOS 屏幕录制权限才能读取 JJ 棋盘"
        case .windowNotFound(let title): "未找到标题为“\(title)”的可见窗口"
        case .invalidPixelBuffer: "ScreenCaptureKit 返回了无效视频帧"
        case .streamUnavailable: "JJ 窗口画面流未启动"
        case .inputTargetUnavailable(let reason): "无法建立 JJ 后台输入目标：\(reason)"
        case .freshWindowFrameUnavailable: "无法从 JJ 窗口取得新鲜的落子前复核画面"
        }
    }
}

public struct JJVisualCaptureStatus: Sendable {
    public let frames: UInt64
    public let emittedStates: UInt64
    public let lastFrameMilliseconds: Double
    public let diagnosticSamples: UInt64
    public let diagnosticFailures: UInt64
    public let windowID: UInt32
    public let geometry: JJVisualBoardGeometry?
    public let pieceRecognitionDiagnostics: [String]
}

public final class JJVisualWindowCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let reader: JJVisualBoardReader
    private let framesPerSecond: Int
    private let diagnosticSampleEveryFrames: UInt64
    private let onSnapshot: @Sendable ([BridgeSnapshot]) -> Void
    private let onDiagnostic: @Sendable (String) -> Void
    private let onError: @Sendable (Error) -> Void
    private let outputQueue = DispatchQueue(
        label: "chuhe.jj-bridge.visual.frames",
        qos: .userInteractive
    )
    private let monitorQueue = DispatchQueue(label: "chuhe.jj-bridge.visual.window")
    private let stateLock = NSLock()
    private var stream: SCStream?
    private var monitorTimer: DispatchSourceTimer?
    private var monitoredWindowID: CGWindowID?
    private var monitoredWindowFrame: CGRect?
    private var monitoredWindowTitle = "JJ象棋"
    private var latestContentFilter: SCContentFilter?
    private var movePreflightActive = false
    private var restarting = false
    private var stopped = false
    private var captureGeneration: UInt64 = 0
    private var frames: UInt64 = 0
    private var emittedStates: UInt64 = 0
    private var diagnosticSamples: UInt64 = 0
    private var diagnosticFailures: UInt64 = 0
    private var latestSnapshot: BridgeSnapshot?
    private var lastFrameMilliseconds = 0.0
    private var lastBoardNoticeMilliseconds: UInt64 = 0
    private var latestGeometry: JJVisualBoardGeometry?
    private var latestPieceRecognitionDiagnostics: [String] = []

    public init(
        framesPerSecond: Int = 60,
        stabilityFrames: Int = 2,
        initialBoard: [String?]? = nil,
        initialSideToMove: String = "red",
        diagnosticSampleEveryFrames: UInt64 = 0,
        detectOpeningReset: Bool = false,
        onSnapshot: @escaping @Sendable ([BridgeSnapshot]) -> Void,
        onDiagnostic: @escaping @Sendable (String) -> Void = { _ in },
        onError: @escaping @Sendable (Error) -> Void
    ) {
        if let initialBoard,
           let seededReader = try? JJVisualBoardReader(
               stabilityFrames: stabilityFrames,
               initialBoard: initialBoard,
               initialSideToMove: initialSideToMove
           ) {
            self.reader = seededReader
        } else {
            self.reader = JJVisualBoardReader(stabilityFrames: stabilityFrames)
        }
        self.reader.openingResetEnabled = detectOpeningReset
        self.framesPerSecond = min(max(framesPerSecond, 15), 60)
        self.diagnosticSampleEveryFrames = diagnosticSampleEveryFrames
        self.onSnapshot = onSnapshot
        self.onDiagnostic = onDiagnostic
        self.onError = onError
    }

    @discardableResult
    public static func requestScreenCapturePermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    public static func hasScreenCapturePermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    public func start(windowTitle: String = "JJ象棋") async throws {
        guard Self.hasScreenCapturePermission() else {
            throw JJVisualWindowCaptureError.screenCapturePermissionRequired
        }
        stateLock.withLock {
            stopped = false
            captureGeneration &+= 1
        }
        do {
            try await startStream(windowTitle: windowTitle)
        } catch {
            // Keep a lightweight monitor alive even when WeChat/JJ is still
            // opening. The stream will attach automatically when the window
            // reappears instead of leaving a permanently dead capture loop.
            let shouldMonitor = stateLock.withLock { () -> Bool in
                guard !stopped else { return false }
                monitoredWindowTitle = windowTitle
                return true
            }
            if shouldMonitor { startMonitoring() }
            throw error
        }
    }

    public func stop() async {
        stateLock.withLock {
            stopped = true
            captureGeneration &+= 1
        }
        stopMonitoring()
        let current = takeStream()
        if let current {
            try? await current.stopCapture()
        }
        JJPaddiRecognitionWorker.shared.shutdown()
    }

    public func verifyCurrentPosition(
        expected: BridgeSnapshot,
        maximumAgeMilliseconds: UInt64 = 500
    ) async throws -> BridgeSnapshot {
        let preflightStarted = DispatchTime.now().uptimeNanoseconds / 1_000_000
        let debugPreflight = ProcessInfo.processInfo.environment["JJ_VISUAL_DEBUG"] == "1"
        stateLock.withLock { movePreflightActive = true }
        defer { stateLock.withLock { movePreflightActive = false } }
        // Verify the frame captured specifically for this command. The old
        // implementation reused the most recent SCStream buffer, queued behind
        // frame inference, then compared raw pixels against another screenshot;
        // selection rings/highlights made that comparison reject unchanged
        // pieces. A fresh full-board Paddi pass is both simpler and safer.
        // Drain an already-running recognition before taking the new
        // screenshot. Otherwise a slow queued frame ages this capture before
        // Paddi even begins. New stream callbacks skip work while the flag is set.
        let drainStarted = DispatchTime.now().uptimeNanoseconds / 1_000_000
        let queueDrainedAt = await withCheckedContinuation { (continuation: CheckedContinuation<UInt64, Never>) in
            outputQueue.async {
                continuation.resume(returning: DispatchTime.now().uptimeNanoseconds / 1_000_000)
            }
        }
        let drainedAt = DispatchTime.now().uptimeNanoseconds / 1_000_000
        if debugPreflight {
            fputs("JJ_PREFLIGHT_DRAIN queueMs=\(queueDrainedAt - drainStarted) resumeMs=\(drainedAt - queueDrainedAt) totalMs=\(drainedAt - drainStarted)\n", stderr)
        }
        let (frame, capturedAt) = try await captureFreshWindowFrame()
        let beforeQueue = DispatchTime.now().uptimeNanoseconds / 1_000_000
        let (verified, queueWaitMilliseconds, recognitionMilliseconds) = try outputQueue.sync {
            let queueEntered = DispatchTime.now().uptimeNanoseconds / 1_000_000
            if debugPreflight {
                fputs("JJ_PREFLIGHT_QUEUE_WAIT ms=\(queueEntered - beforeQueue)\n", stderr)
            }
            guard queueEntered >= capturedAt,
                  queueEntered - capturedAt <= maximumAgeMilliseconds else {
                throw JJVisualBoardReaderError.lowConfidenceDiagnostic(
                    "preflight=failed reason=stale_before_recognition ageMs=\(queueEntered >= capturedAt ? queueEntered - capturedAt : UInt64.max) maxAgeMs=\(maximumAgeMilliseconds)"
                )
            }
            let recognitionStarted = queueEntered
            let result = try reader.verifyCurrentPosition(frame, expected: expected)
            let recognitionEnded = DispatchTime.now().uptimeNanoseconds / 1_000_000
            return (result, queueEntered - beforeQueue, recognitionEnded - recognitionStarted)
        }
        let verifiedAt = DispatchTime.now().uptimeNanoseconds / 1_000_000
        if debugPreflight {
            fputs("JJ_PREFLIGHT_TOTAL recognitionElapsedMs=\(verifiedAt - preflightStarted) freshCaptureAgeMs=\(verifiedAt >= capturedAt ? verifiedAt - capturedAt : UInt64.max)\n", stderr)
        }
        guard verifiedAt >= capturedAt,
              verifiedAt - capturedAt <= maximumAgeMilliseconds else {
            throw JJVisualBoardReaderError.lowConfidenceDiagnostic(
                "preflight=failed reason=fresh_check_expired elapsedMs=\(verifiedAt >= capturedAt ? verifiedAt - capturedAt : UInt64.max) maxAgeMs=\(maximumAgeMilliseconds) drainMs=\(drainedAt - drainStarted) queueWaitMs=\(queueWaitMilliseconds) paddiMs=\(recognitionMilliseconds)"
            )
        }
        if debugPreflight {
            fputs("JJ_PREFLIGHT_FRESH_FRAME ageMs=\(verifiedAt - capturedAt) recognitionMs=\(verifiedAt - preflightStarted) boardHash=\(verified.boardHash)\n", stderr)
        }
        fputs(
            "JJ_PREFLIGHT_VERIFIED totalMs=\(verifiedAt - preflightStarted) drainMs=\(drainedAt - drainStarted) captureMs=\(capturedAt - drainedAt) queueWaitMs=\(queueWaitMilliseconds) paddiMs=\(recognitionMilliseconds) freshFrameAgeMs=\(verifiedAt - capturedAt) boardHash=\(verified.boardHash)\n",
            stderr
        )
        return verified
    }

    public func status() -> JJVisualCaptureStatus {
        stateLock.withLock {
            JJVisualCaptureStatus(
                frames: frames,
                emittedStates: emittedStates,
                lastFrameMilliseconds: lastFrameMilliseconds,
                diagnosticSamples: diagnosticSamples,
                diagnosticFailures: diagnosticFailures,
                windowID: monitoredWindowID ?? 0,
                geometry: latestGeometry,
                pieceRecognitionDiagnostics: latestPieceRecognitionDiagnostics
            )
        }
    }

    public func mouseCalibration() throws -> JJBoardCalibration {
        let current = stateLock.withLock {
            (monitoredWindowID, latestGeometry)
        }
        guard let windowID = current.0,
              let geometry = current.1,
              let windowFrame = Self.onScreenWindowFrame(windowID: windowID) else {
            throw JJVisualWindowCaptureError.streamUnavailable
        }
        return try geometry.mouseCalibration(inWindowFrame: windowFrame)
    }

    /// Resolve the captured JJ window and retain its current owner/frame metadata.
    public func mouseInputTarget() throws -> JJMouseInputTarget {
        let target = stateLock.withLock { (monitoredWindowID, monitoredWindowTitle) }
        guard let windowID = target.0,
              let windowInfo = (CGWindowListCopyWindowInfo(
                [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
              ) as? [[String: Any]])?.first(where: {
                ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == windowID
              }),
              (windowInfo[kCGWindowName as String] as? String) == target.1,
              let pidNumber = windowInfo[kCGWindowOwnerPID as String] as? NSNumber,
              let bounds = windowInfo[kCGWindowBounds as String] as? [String: CGFloat],
              let x = bounds["X"],
              let y = bounds["Y"],
              let width = bounds["Width"],
              let height = bounds["Height"] else {
            throw JJVisualWindowCaptureError.inputTargetUnavailable("截图对应的 JJ 窗口已关闭或窗口 ID 发生变化")
        }
        let pid = pid_t(pidNumber.int32Value)
        return JJMouseInputTarget(
            processID: pid,
            windowID: windowID,
            applicationID: "com.tencent.xinWeChat",
            windowFrame: CGRect(x: x, y: y, width: width, height: height)
        )
    }

    public func expectMove(
        from: String,
        to: String,
        expectedAfterHash: String
    ) throws {
        try outputQueue.sync {
            try reader.expectMove(
                fromICCS: from,
                toICCS: to,
                expectedAfterHash: expectedAfterHash
            )
        }
    }

    public func hasDetectedOpeningReset() -> Bool {
        outputQueue.sync { reader.openingResetDetected }
    }

    public func requestCurrentGameRead(gameID: String) {
        outputQueue.async { self.reader.requestCurrentGameRead(gameID: gameID) }
    }

    public func cancelExpectedMove() {
        outputQueue.sync {
            reader.cancelExpectedMove()
        }
    }

    public func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of outputType: SCStreamOutputType
    ) {
        guard outputType == .screen, sampleBuffer.isValid,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }
        let (frameNumber, skipForMovePreflight) = stateLock.withLock {
            frames += 1
            return (frames, movePreflightActive)
        }
        // Avoid even locking the video buffer while the fresh preflight owns
        // the recognition path.
        if skipForMovePreflight { return }
        let started = ContinuousClock.now
        defer {
            let elapsed = Self.milliseconds(started.duration(to: .now))
            if elapsed >= 250, ProcessInfo.processInfo.environment["JJ_VISUAL_DEBUG"] == "1" {
                fputs("JJ_VISUAL_SLOW_FRAME frame=\(frameNumber) elapsedMs=\(elapsed)\n", stderr)
            }
        }
        let lockResult = CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        guard lockResult == kCVReturnSuccess,
              let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            onError(JJVisualWindowCaptureError.invalidPixelBuffer)
            return
        }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        do {
            let frame = try JJVisualFrame(
                width: CVPixelBufferGetWidth(pixelBuffer),
                height: CVPixelBufferGetHeight(pixelBuffer),
                bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                borrowedPixels: baseAddress.assumingMemoryBound(to: UInt8.self)
            )
            let snapshot = try reader.ingest(frame)
            if frameNumber % 60 == 0,
               let expected = reader.expectedMoveDiagnostic() {
                fputs(
                    "JJ_VISUAL_EXPECTED_MOVE_HEARTBEAT frame=\(frameNumber) emitted=\(snapshot != nil) \(expected) \(reader.ingestDiagnostic())\n",
                    stderr
                )
                fflush(stderr)
            } else if frameNumber % 60 == 0 {
                fputs(
                    "JJ_VISUAL_TRACKING_HEARTBEAT frame=\(frameNumber) emitted=\(snapshot != nil) \(reader.positionDiagnostic()) \(reader.ingestDiagnostic())\n",
                    stderr
                )
                fflush(stderr)
            }
            let snapshotBatch = reader.takeLastSnapshotBatch()
            let snapshotsToPublish: [BridgeSnapshot]
            if !snapshotBatch.isEmpty {
                snapshotsToPublish = snapshotBatch
            } else if let snapshot {
                snapshotsToPublish = [snapshot]
            } else {
                snapshotsToPublish = []
            }
            let diagnosticExpected = stateLock.withLock { () -> BridgeSnapshot? in
                if let snapshot { latestSnapshot = snapshot }
                guard diagnosticSampleEveryFrames > 0,
                      frameNumber % diagnosticSampleEveryFrames == 0 else {
                    return nil
                }
                return latestSnapshot
            }
            if let diagnosticExpected {
                do {
                    let verified = try reader.verifyCurrentPosition(frame, expected: diagnosticExpected)
                    stateLock.withLock { diagnosticSamples += 1 }
                    onDiagnostic("JJ_PROBE_DIAGNOSTIC_OK frame=\(frameNumber) sideToMove=\(verified.sideToMove) hash=\(verified.boardHash)")
                } catch {
                    stateLock.withLock {
                        diagnosticSamples += 1
                        diagnosticFailures += 1
                    }
                    onDiagnostic("JJ_PROBE_DIAGNOSTIC_REJECT frame=\(frameNumber) reason=\(error.localizedDescription)")
                }
            }
            let geometry = reader.geometry()
            let pieceDiagnostics = reader.pieceRecognitionDiagnostics()
            let milliseconds = Self.milliseconds(started.duration(to: .now))
            stateLock.withLock {
                lastFrameMilliseconds = milliseconds
                if let geometry {
                    latestGeometry = geometry
                }
                if !pieceDiagnostics.isEmpty {
                    latestPieceRecognitionDiagnostics = pieceDiagnostics
                }
                emittedStates += UInt64(snapshotsToPublish.count)
            }
            if !snapshotsToPublish.isEmpty { onSnapshot(snapshotsToPublish) }
        } catch JJVisualBoardReaderError.lowConfidence {
            // A transition, animation or transient overlay is ignored until a
            // later frame supplies a stable board.
            notifyBoardIssue(JJVisualBoardReaderError.lowConfidence)
        } catch JJVisualBoardReaderError.lowConfidenceDiagnostic(let detail) {
            notifyBoardIssue(JJVisualBoardReaderError.lowConfidenceDiagnostic(detail))
        } catch JJVisualBoardReaderError.standardBoardNotFound,
                JJVisualBoardReaderError.boardNotCalibrated {
            // Calibration retries are rate-limited by the reader while the
            // lobby or a non-standard frame is visible.
            notifyBoardIssue(JJVisualBoardReaderError.standardBoardNotFound)
        } catch {
            onError(error)
        }
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        onError(error)
        let title = stateLock.withLock { () -> String? in
            // Ignore callbacks from streams that were deliberately detached
            // while replacing the capture window or handling an explicit stop.
            guard !restarting, !stopped, self.stream === stream else { return nil }
            restarting = true
            return monitoredWindowTitle
        }
        guard let title else { return }
        Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            do {
                try await startStream(windowTitle: title)
            } catch {
                notifyBoardIssue(error)
            }
            stateLock.withLock {
                restarting = false
            }
        }
    }

    private func startStream(windowTitle: String) async throws {
        guard let generation = stateLock.withLock({ () -> UInt64? in
            guard !stopped else { return nil }
            return captureGeneration
        }) else { return }
        let previousStream = takeStream()
        if let previousStream { try? await previousStream.stopCapture() }
        stateLock.withLock {
            latestContentFilter = nil
            monitoredWindowTitle = windowTitle
        }
        let hadGeometry = outputQueue.sync { () -> Bool in
            let hadGeometry = reader.geometry() != nil
            if hadGeometry { reader.prepareForRecalibration() }
            return hadGeometry
        }
        if hadGeometry {
            stateLock.withLock {
                latestGeometry = nil
            }
        }
        stateLock.withLock {
            monitoredWindowTitle = windowTitle
        }
        let window = try await Self.findWindow(windowTitle)
        guard stateLock.withLock({ !stopped && captureGeneration == generation }) else {
            throw JJVisualWindowCaptureError.streamUnavailable
        }

        let filter = SCContentFilter(desktopIndependentWindow: window)
        let configuration = SCStreamConfiguration()
        let contentRectangle: CGRect
        if #available(macOS 14.0, *) {
            contentRectangle = filter.contentRect
        } else {
            contentRectangle = window.frame
        }
        configuration.width = max(1, Int(contentRectangle.width.rounded()))
        configuration.height = max(1, Int(contentRectangle.height.rounded()))
        configuration.minimumFrameInterval = CMTime(
            value: 1,
            timescale: CMTimeScale(framesPerSecond)
        )
        configuration.queueDepth = 2
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.showsCursor = false

        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: outputQueue)
        try await stream.startCapture()
        let accepted = stateLock.withLock { () -> Bool in
            guard !stopped, captureGeneration == generation else { return false }
            self.stream = stream
            monitoredWindowID = window.windowID
            monitoredWindowFrame = window.frame
            latestContentFilter = filter
            return true
        }
        guard accepted else {
            try? await stream.stopCapture()
            throw JJVisualWindowCaptureError.streamUnavailable
        }
        startMonitoring()
    }

    static func findWindow(_ windowTitle: String) async throws -> SCWindow {
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: true
            )
        } catch {
            throw JJVisualWindowCaptureError.freshWindowFrameUnavailable
        }
        guard let window = content.windows.first(where: {
            $0.title == windowTitle
                && $0.owningApplication?.bundleIdentifier == "com.tencent.xinWeChat"
                && $0.frame.width > 200
                && $0.frame.height > 300
        }) else {
            throw JJVisualWindowCaptureError.windowNotFound(windowTitle)
        }
        return window
    }

    private func takeStream() -> SCStream? {
        stateLock.withLock {
            let current = stream
            stream = nil
            latestContentFilter = nil
            return current
        }
    }

    private func captureFreshWindowFrame() async throws -> (JJVisualFrame, UInt64) {
        guard let filter = stateLock.withLock({ latestContentFilter }) else {
            throw JJVisualWindowCaptureError.freshWindowFrameUnavailable
        }
        let image = try await Self.captureImage(filter: filter)
        let capturedAt = DispatchTime.now().uptimeNanoseconds / 1_000_000
        return (try JJVisualFrame(cgImage: image), capturedAt)
    }

    static func captureImage(filter: SCContentFilter) async throws -> CGImage {
        let configuration = SCStreamConfiguration()
        let contentRectangle = filter.contentRect
        configuration.width = max(1, Int(contentRectangle.width.rounded()))
        configuration.height = max(1, Int(contentRectangle.height.rounded()))
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.showsCursor = false
        let image: CGImage
        do {
            image = try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: configuration
            )
        } catch {
            throw JJVisualWindowCaptureError.freshWindowFrameUnavailable
        }
        return image
    }

    private func startMonitoring() {
        stopMonitoring()
        let timer = DispatchSource.makeTimerSource(queue: monitorQueue)
        timer.schedule(deadline: .now() + .milliseconds(500), repeating: .milliseconds(500))
        timer.setEventHandler { [weak self] in
            self?.checkWindowFrame()
        }
        stateLock.withLock {
            monitorTimer = timer
        }
        timer.resume()
    }

    private func stopMonitoring() {
        let timer = stateLock.withLock {
            let current = monitorTimer
            monitorTimer = nil
            return current
        }
        timer?.setEventHandler {}
        timer?.cancel()
    }

    private func checkWindowFrame() {
        let current = stateLock.withLock {
            (monitoredWindowID, monitoredWindowFrame, monitoredWindowTitle, restarting, stream != nil, stopped)
        }
        guard !current.3, !current.5 else { return }
        let frameChanged: Bool
        if current.4, let windowID = current.0, let previousFrame = current.1,
           let updatedFrame = Self.onScreenWindowFrame(windowID: windowID) {
            frameChanged = abs(updatedFrame.minX - previousFrame.minX) > 1
                || abs(updatedFrame.minY - previousFrame.minY) > 1
                || abs(updatedFrame.width - previousFrame.width) > 1
                || abs(updatedFrame.height - previousFrame.height) > 1
        } else {
            // The old window may have been closed, minimized or replaced by a
            // new JJ game window. Retry discovery until the expected WeChat
            // window is available again.
            frameChanged = true
        }
        guard frameChanged else {
            return
        }
        stateLock.withLock {
            restarting = true
        }
        Task {
            do {
                try await startStream(windowTitle: current.2)
            } catch {
                notifyBoardIssue(error)
            }
            stateLock.withLock {
                restarting = false
            }
        }
    }

    private func notifyBoardIssue(_ error: Error) {
        let now = DispatchTime.now().uptimeNanoseconds / 1_000_000
        let shouldNotify = stateLock.withLock { () -> Bool in
            guard now - lastBoardNoticeMilliseconds >= 5_000 else { return false }
            lastBoardNoticeMilliseconds = now
            return true
        }
        if shouldNotify {
            onError(error)
        }
    }

    private static func onScreenWindowFrame(windowID: CGWindowID) -> CGRect? {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for window in windows {
            guard (window[kCGWindowNumber as String] as? NSNumber)?.uint32Value == windowID,
                  let bounds = window[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = bounds["X"], let y = bounds["Y"],
                  let width = bounds["Width"], let height = bounds["Height"] else {
                continue
            }
            return CGRect(x: x, y: y, width: width, height: height)
        }
        return nil
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) * 1_000
            + Double(components.attoseconds) / 1_000_000_000_000_000
    }
}
