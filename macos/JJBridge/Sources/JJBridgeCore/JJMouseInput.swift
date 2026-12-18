import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

public enum JJAccessibilityPermission {
    public static func isTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    @discardableResult
    public static func requestPrompt() -> Bool {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }
}

public struct JJBoardOrientation: Equatable, Sendable {
    public let mirrorFiles: Bool
    public let mirrorRanks: Bool

    public init(mirrorFiles: Bool = false, mirrorRanks: Bool = false) {
        self.mirrorFiles = mirrorFiles
        self.mirrorRanks = mirrorRanks
    }

    public static let redAtBottom = JJBoardOrientation()
    public static let redAtTop = JJBoardOrientation(mirrorRanks: true)
    public static let rotated180 = JJBoardOrientation(mirrorFiles: true, mirrorRanks: true)
}

public struct JJBoardCalibration: Equatable, Sendable {
    public let intersectionBounds: CGRect
    public let orientation: JJBoardOrientation
    private let xIntersections: [CGFloat]?
    private let yIntersections: [CGFloat]?

    public init(intersectionBounds: CGRect, orientation: JJBoardOrientation = .redAtBottom) throws {
        guard intersectionBounds.minX.isFinite,
              intersectionBounds.minY.isFinite,
              intersectionBounds.width.isFinite,
              intersectionBounds.height.isFinite,
              intersectionBounds.width > 0,
              intersectionBounds.height > 0 else {
            throw JJMouseInputError.invalidCalibration
        }
        self.intersectionBounds = intersectionBounds
        self.orientation = orientation
        self.xIntersections = nil
        self.yIntersections = nil
    }

    /// Stores the actual detected screen coordinates of all 9 files and 10
    /// ranks. Visual calibration can be slightly non-uniform (especially in
    /// the vertical direction); reducing it to a bounding rectangle and
    /// interpolating equal steps can move clicks away from JJ intersections.
    public init(
        xIntersections: [CGFloat],
        yIntersections: [CGFloat],
        orientation: JJBoardOrientation = .redAtBottom
    ) throws {
        guard xIntersections.count == 9,
              yIntersections.count == 10,
              xIntersections.allSatisfy(\.isFinite),
              yIntersections.allSatisfy(\.isFinite),
              zip(xIntersections, xIntersections.dropFirst()).allSatisfy({ $0 < $1 }),
              zip(yIntersections, yIntersections.dropFirst()).allSatisfy({ $0 < $1 }) else {
            throw JJMouseInputError.invalidCalibration
        }
        self.intersectionBounds = CGRect(
            x: xIntersections[0],
            y: yIntersections[0],
            width: xIntersections[8] - xIntersections[0],
            height: yIntersections[9] - yIntersections[0]
        )
        self.orientation = orientation
        self.xIntersections = xIntersections
        self.yIntersections = yIntersections
    }

    public func point(forICCS value: String) throws -> CGPoint {
        let characters = Array(value)
        guard characters.count == 2,
              characters[0] >= "a", characters[0] <= "i",
              characters[1] >= "0", characters[1] <= "9" else {
            throw JJMouseInputError.invalidCoordinate(value)
        }
        let file = Int(characters[0].asciiValue! - Character("a").asciiValue!)
        let rank = Int(characters[1].asciiValue! - Character("0").asciiValue!)
        return try point(file: file, rank: rank)
    }

    public func point(square: Int) throws -> CGPoint {
        guard (0..<90).contains(square) else { throw JJMouseInputError.invalidCoordinate(String(square)) }
        return try point(file: square % 9, rank: square / 9)
    }

    private func point(file: Int, rank: Int) throws -> CGPoint {
        let displayFile = orientation.mirrorFiles ? 8 - file : file
        let displayRank = orientation.mirrorRanks ? 9 - rank : rank
        let x: CGFloat
        let y: CGFloat
        if let xIntersections, let yIntersections {
            x = xIntersections[displayFile]
            y = yIntersections[displayRank]
        } else {
            let xStep = intersectionBounds.width / 8
            let yStep = intersectionBounds.height / 9
            x = intersectionBounds.minX + CGFloat(displayFile) * xStep
            y = intersectionBounds.minY + CGFloat(displayRank) * yStep
        }
        let point = CGPoint(
            x: x,
            y: y
        )
        guard intersectionBounds.insetBy(dx: -0.5, dy: -0.5).contains(point) else {
            throw JJMouseInputError.invalidCalibration
        }
        return point
    }
}

public struct JJMoveCommand: Codable, Equatable, Sendable {
    public let type: String
    public let requestId: String
    public let gameID: String
    public let mover: String
    public let from: String
    public let to: String
    public let beforeHash: String
    public let expectedAfterHash: String

    public init(
        type: String,
        requestId: String,
        gameID: String,
        mover: String,
        from: String,
        to: String,
        beforeHash: String,
        expectedAfterHash: String
    ) {
        self.type = type
        self.requestId = requestId
        self.gameID = gameID
        self.mover = mover
        self.from = from
        self.to = to
        self.beforeHash = beforeHash
        self.expectedAfterHash = expectedAfterHash
    }
}

public enum JJMouseInputError: Error, Equatable, LocalizedError {
    case accessibilityPermissionRequired
    case invalidCalibration
    case invalidCoordinate(String)
    case invalidCommand(String)
    case snapshotMismatch
    case backgroundDriverFailed(String)
    case foregroundUnavailableBeforeClick
    case moveAlreadyPending
    case confirmationFailed
    case confirmationMismatch

    public var errorDescription: String? {
        switch self {
        case .accessibilityPermissionRequired: "需要 macOS 辅助功能权限才能发送联动点击"
        case .invalidCalibration: "JJ 棋盘坐标校准无效"
        case .invalidCoordinate(let value): "JJ 棋盘坐标无效：\(value)"
        case .invalidCommand(let reason): "JJ 鼠标命令无效：\(reason)"
        case .snapshotMismatch: "JJ 当前稳定棋盘与着法起点摘要不一致"
        case .backgroundDriverFailed(let reason): "后台输入驱动失败：\(reason)"
        case .foregroundUnavailableBeforeClick: "JJ 窗口未到前台，未发送鼠标点击"
        case .moveAlreadyPending: "上一着鼠标命令尚未完成同步确认"
        case .confirmationFailed: "JJ 棋盘同步确认超时或失败"
        case .confirmationMismatch: "JJ 落子后的稳定棋盘与预期摘要不一致"
        }
    }
}

public struct JJMouseInputTarget: Equatable, Sendable {
    public let processID: pid_t
    public let windowID: CGWindowID
    public let applicationID: String
    public let windowFrame: CGRect

    public init(
        processID: pid_t,
        windowID: CGWindowID,
        applicationID: String,
        windowFrame: CGRect
    ) {
        self.processID = processID
        self.windowID = windowID
        self.applicationID = applicationID
        self.windowFrame = windowFrame
    }
}

public protocol JJMouseEventPosting: Sendable {
    func click(at point: CGPoint, target: JJMouseInputTarget) throws
    func clickMove(from: CGPoint, to: CGPoint, target: JJMouseInputTarget,
                   delayNanoseconds: UInt64, onClickSent: @Sendable (CGPoint) -> Void) async throws
}

public extension JJMouseEventPosting {
    func clickMove(from: CGPoint, to: CGPoint, target: JJMouseInputTarget,
                   delayNanoseconds: UInt64, onClickSent: @Sendable (CGPoint) -> Void) async throws {
        try click(at: from, target: target)
        onClickSent(from)
        if delayNanoseconds > 0 { try await Task.sleep(nanoseconds: delayNanoseconds) }
        try click(at: to, target: target)
        onClickSent(to)
    }
}

public protocol JJMouseClickSending: Sendable {
    func click(appID: String, x: Int, y: Int) throws
}

public final class JJUnixMouseClickClient: JJMouseClickSending, @unchecked Sendable {
    private struct Request: Encodable {
        let app: String
        let x: Int
        let y: Int
    }

    private struct Response: Decodable {
        let ok: Bool
        let error: String?
    }

    private let socketPath: String
    private let timeoutSeconds: Int

    public init(
        socketPath: String = ProcessInfo.processInfo.environment["JJ_COMPUTER_USE_DAEMON_SOCKET"]
            ?? ".runtime/jj-computer-use.sock",
        timeoutSeconds: Int = 15
    ) {
        self.socketPath = socketPath
        self.timeoutSeconds = max(1, timeoutSeconds)
    }

    public func click(appID: String, x: Int, y: Int) throws {
        let absolutePath = URL(fileURLWithPath: socketPath).standardizedFileURL.path
        let pathBytes = Array(absolutePath.utf8CString)
        guard pathBytes.count <= MemoryLayout.size(ofValue: sockaddr_un().sun_path) else {
            throw JJMouseInputError.backgroundDriverFailed("后台输入 socket 路径过长")
        }
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            throw JJMouseInputError.backgroundDriverFailed(String(cString: strerror(errno)))
        }
        defer { Darwin.close(descriptor) }
        var noSignal: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout.size(ofValue: noSignal)))
        var timeout = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: pathBytes.count) { destination in
                pathBytes.withUnsafeBufferPointer { source in
                    destination.update(from: source.baseAddress!, count: pathBytes.count)
                }
            }
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            throw JJMouseInputError.backgroundDriverFailed(String(cString: strerror(errno)))
        }

        var payload = try JSONEncoder().encode(Request(app: appID, x: x, y: y))
        payload.append(0x0a)
        try payload.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < rawBuffer.count {
                let written = Darwin.write(descriptor, base.advanced(by: offset), rawBuffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw JJMouseInputError.backgroundDriverFailed(String(cString: strerror(errno)))
                }
                offset += written
            }
        }

        var responseData = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while responseData.count <= 64 * 1024 {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw JJMouseInputError.backgroundDriverFailed(String(cString: strerror(errno)))
            }
            if count == 0 { break }
            responseData.append(buffer, count: count)
            if buffer[0..<count].contains(0x0a) { break }
        }
        guard let newline = responseData.firstIndex(of: 0x0a) else {
            throw JJMouseInputError.backgroundDriverFailed("后台输入 daemon 未返回结果")
        }
        let response = try JSONDecoder().decode(Response.self, from: responseData[..<newline])
        guard response.ok else {
            throw JJMouseInputError.backgroundDriverFailed(response.error ?? "unknown error")
        }
    }
}

public final class JJComputerUseMousePoster: JJMouseEventPosting, @unchecked Sendable {
    private let clickSender: any JJMouseClickSending

    public init(clickSender: any JJMouseClickSending = JJUnixMouseClickClient()) {
        self.clickSender = clickSender
    }

    public func click(at point: CGPoint, target: JJMouseInputTarget) throws {
        guard target.windowFrame.contains(point) else {
            throw JJMouseInputError.invalidCalibration
        }
        let localX = Int((point.x - target.windowFrame.minX).rounded())
        let localY = Int((point.y - target.windowFrame.minY).rounded())
        try clickSender.click(appID: target.applicationID, x: localX, y: localY)
        fputs(
            "JJ_COMPUTER_USE_CLICK_POSTED app=\(target.applicationID) window=\(target.windowID) local=(\(localX),\(localY)) screen=(\(point.x),\(point.y))\n",
            stderr
        )
    }
}

/// Uses JXA + System Events to validate the foreground WeChat window, then
/// posts native CoreGraphics mouse events at global screen coordinates.
/// This intentionally brings WeChat to the front and moves the system pointer.
public final class JJAppleScriptMousePoster: JJMouseEventPosting, @unchecked Sendable {
    private static let script = #"""
    ObjC.import("Foundation");
    ObjC.import("CoreGraphics");

    function run(argv) {
        if (argv.length !== 7 && argv.length !== 10) throw new Error("AppleScript mouse argument count mismatch");
        var targetPID = Number(argv[0]);
        var clickX = Number(argv[1]);
        var clickY = Number(argv[2]);
        var expectedX = Number(argv[3]);
        var expectedY = Number(argv[4]);
        var expectedWidth = Number(argv[5]);
        var expectedHeight = Number(argv[6]);

        if (![targetPID, clickX, clickY, expectedX, expectedY, expectedWidth, expectedHeight].every(Number.isFinite)) {
            throw new Error("AppleScript mouse arguments must be finite numbers");
        }

        var destination = argv.length === 10 ? [Number(argv[7]), Number(argv[8])] : null;
        var delay = destination ? Number(argv[9]) : 0;
        if (destination && (!destination.every(Number.isFinite) || !Number.isFinite(delay) || delay < 0)) {
            throw new Error("AppleScript destination arguments must be finite numbers");
        }
        var systemEvents = Application("System Events");
        function click(clickX, clickY) {
            var matchingProcesses = systemEvents.processes.whose({ unixId: targetPID })();
            if (matchingProcesses.length !== 1) throw new Error("目标微信进程不存在或不唯一");
            var targetProcess = matchingProcesses[0];
            if (targetProcess.name() !== "WeChat") throw new Error("目标进程不是 WeChat");

            var matchingWindows = targetProcess.windows.whose({ name: "JJ象棋" })();
            if (matchingWindows.length !== 1) throw new Error("没有唯一的 JJ象棋 窗口");
            var targetWindow = matchingWindows[0];
            var windowPosition = targetWindow.position();
            var windowSize = targetWindow.size();
            var windowX = Number(windowPosition[0]);
            var windowY = Number(windowPosition[1]);
            var windowWidth = Number(windowSize[0]);
            var windowHeight = Number(windowSize[1]);

            if (Math.abs(windowX - expectedX) > 2) throw new Error("JJ 窗口 X 坐标已变化");
            if (Math.abs(windowY - expectedY) > 2) throw new Error("JJ 窗口 Y 坐标已变化");
            if (Math.abs(windowWidth - expectedWidth) > 2) throw new Error("JJ 窗口宽度已变化");
            if (Math.abs(windowHeight - expectedHeight) > 2) throw new Error("JJ 窗口高度已变化");
            if (clickX < windowX || clickX > windowX + windowWidth) throw new Error("点击 X 坐标超出 JJ 窗口");
            if (clickY < windowY || clickY > windowY + windowHeight) throw new Error("点击 Y 坐标超出 JJ 窗口");

            // Preserve the previously validated JJ input cadence: explicitly
            // activate WeChat and allow the mini-program canvas to settle before
            // every click. A frontmost flag alone does not mean the canvas has
            // finished processing the preceding selection event.
            targetProcess.frontmost = true;
            $.NSThread.sleepForTimeInterval(0.2);
            if (!targetProcess.frontmost()) {
                // Only the standalone click can report that the entire request
                // sent no input. A batched move may have posted its source.
                if (destination === null) return null;
                throw new Error("WeChat did not become frontmost; refusing mouse event");
            }

            var point = $.CGPointMake(clickX, clickY);
            function postMouseEvent(eventType) {
                var event = $.CGEventCreateMouseEvent($(), eventType, point, $());
                if (event === null) throw new Error("CGEventCreateMouseEvent failed");
                $.CGEventPost($.kCGHIDEventTap, event);
            }

            postMouseEvent($.kCGEventMouseMoved);
            $.NSThread.sleepForTimeInterval(0.03);
            postMouseEvent($.kCGEventLeftMouseDown);
            $.NSThread.sleepForTimeInterval(0.05);
            postMouseEvent($.kCGEventLeftMouseUp);
            $.NSThread.sleepForTimeInterval(0.05);
            if (!targetProcess.frontmost()) throw new Error("WeChat lost foreground during the mouse event");
            return Date.now();
        }

        var sourceAt = click(clickX, clickY);
        if (sourceAt === null) return JSON.stringify({ result: "foreground_unavailable_before_click", pid: targetPID });
        var destinationAt = null;
        if (destination) {
            $.NSThread.sleepForTimeInterval(delay);
            destinationAt = click(destination[0], destination[1]);
        }
        return JSON.stringify({ result: "clicked", pid: targetPID, screen: [clickX, clickY],
            destination: destination, sourceAtMs: sourceAt, destinationAtMs: destinationAt, frontmost: true });
    }
    """#

    public init() {}

    public func click(at point: CGPoint, target: JJMouseInputTarget) throws {
        try post(from: point, to: nil, target: target, delayNanoseconds: 0)
    }

    public func clickMove(from: CGPoint, to: CGPoint, target: JJMouseInputTarget,
                          delayNanoseconds: UInt64, onClickSent: @Sendable (CGPoint) -> Void) async throws {
        try Task.checkCancellation()
        try post(from: from, to: to, target: target, delayNanoseconds: delayNanoseconds)
        // The one JXA invocation returns only after both clicks; the game
        // itself must still confirm the expected 90-square position.
        onClickSent(from)
        onClickSent(to)
    }

    private func post(from point: CGPoint, to destination: CGPoint?, target: JJMouseInputTarget,
                      delayNanoseconds: UInt64) throws {
        guard target.applicationID == "com.tencent.xinWeChat" else {
            throw JJMouseInputError.backgroundDriverFailed("AppleScript 输入仅允许微信应用")
        }
        guard target.windowFrame.contains(point),
              destination.map({ target.windowFrame.contains($0) }) ?? true else {
            throw JJMouseInputError.invalidCalibration
        }

        let x = Int(point.x.rounded())
        let y = Int(point.y.rounded())
        let frame = target.windowFrame
        var arguments = [
            String(target.processID), String(x), String(y),
            String(Int(frame.minX.rounded())), String(Int(frame.minY.rounded())),
            String(Int(frame.width.rounded())), String(Int(frame.height.rounded())),
        ]
        if let destination {
            arguments += [String(Int(destination.x.rounded())), String(Int(destination.y.rounded())),
                          String(Double(delayNanoseconds) / 1_000_000_000)]
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-l", "JavaScript", "-e", Self.script] + arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output

        do {
            try process.run()
        } catch {
            throw JJMouseInputError.backgroundDriverFailed("无法启动 osascript：\(error.localizedDescription)")
        }
        process.waitUntilExit()
        let outputText = String(
            data: output.fileHandleForReading.readDataToEndOfFile(),
            encoding: .utf8
        )?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard process.terminationStatus == 0 else {
            throw JJMouseInputError.backgroundDriverFailed(
                outputText.isEmpty ? "osascript 退出码 \(process.terminationStatus)" : outputText
            )
        }
        if destination == nil, let receipt = try? JSONSerialization.jsonObject(with: Data(outputText.utf8)) as? [String: Any],
           receipt["result"] as? String == "foreground_unavailable_before_click",
           receipt["pid"] as? Int == Int(target.processID) {
            throw JJMouseInputError.foregroundUnavailableBeforeClick
        }
        fputs(
            "JJ_APPLESCRIPT_CLICK_POSTED app=\(target.applicationID) pid=\(target.processID) window=\(target.windowID) screen=(\(x),\(y)) result=\(outputText)\n",
            stderr
        )
    }
}

public actor JJMouseController {
    /// JJ's rendered board needs time to process source selection before the
    /// destination click; keep this above several display frames.
    public static let defaultInterClickDelayNanoseconds: UInt64 = 300_000_000
    private let poster: any JJMouseEventPosting
    private let permissionCheck: @Sendable () -> Bool
    private let interClickDelayNanoseconds: UInt64
    private let onClickSent: @Sendable (CGPoint) -> Void

    public init(
        poster: any JJMouseEventPosting = JJComputerUseMousePoster(),
        permissionCheck: @escaping @Sendable () -> Bool = JJAccessibilityPermission.isTrusted,
        interClickDelayNanoseconds: UInt64 = defaultInterClickDelayNanoseconds,
        onClickSent: @escaping @Sendable (CGPoint) -> Void = { _ in }
    ) {
        self.poster = poster
        self.permissionCheck = permissionCheck
        self.interClickDelayNanoseconds = interClickDelayNanoseconds
        self.onClickSent = onClickSent
    }

    public func execute(
        command: JJMoveCommand,
        calibration: JJBoardCalibration,
        target: JJMouseInputTarget,
        currentSnapshot: BridgeSnapshot,
        awaitStableSnapshot: @Sendable () async throws -> BridgeSnapshot
    ) async throws -> BridgeSnapshot {
        guard command.type == "jj.move",
              !command.requestId.isEmpty,
              !command.gameID.isEmpty,
              !command.mover.isEmpty,
              !command.expectedAfterHash.isEmpty,
              command.expectedAfterHash != command.beforeHash else {
            throw JJMouseInputError.invalidCommand("着法字段不完整")
        }
        guard command.gameID == currentSnapshot.gameID,
              command.mover == currentSnapshot.sideToMove,
              command.beforeHash == currentSnapshot.boardHash else {
            throw JJMouseInputError.snapshotMismatch
        }
        guard permissionCheck() else { throw JJMouseInputError.accessibilityPermissionRequired }
        let from = try calibration.point(forICCS: command.from)
        let to = try calibration.point(forICCS: command.to)
        let inputStarted = DispatchTime.now().uptimeNanoseconds / 1_000_000
        try await poster.clickMove(from: from, to: to, target: target,
                                   delayNanoseconds: interClickDelayNanoseconds, onClickSent: onClickSent)
        let postedAt = DispatchTime.now().uptimeNanoseconds / 1_000_000
        fputs("JJ_MOVE_TIMING request=\(command.requestId) stage=destination_posted monotonicMs=\(postedAt) inputMs=\(postedAt - inputStarted)\n", stderr)
        let confirmed: BridgeSnapshot
        do {
            confirmed = try await awaitStableSnapshot()
        } catch {
            throw JJMouseInputError.confirmationFailed
        }
        guard confirmed.gameID == command.gameID,
              confirmed.boardHash == command.expectedAfterHash,
              confirmed.sideToMove != command.mover else {
            throw JJMouseInputError.confirmationMismatch
        }
        return confirmed
    }
}
