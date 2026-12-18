import AppKit
import Foundation
@preconcurrency import Network
import JJBridgeCore

private func bridgeRuntimeDirectory() -> URL {
    if let path = ProcessInfo.processInfo.environment["JJ_RUNTIME_DIR"], !path.isEmpty {
        return URL(fileURLWithPath: path, isDirectory: true)
    }
    return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent(".runtime", isDirectory: true)
}

private struct SnapshotInputLine: Decodable {
    let type: String
    let gameID: String
    let board: [String?]
    let sideToMove: String
    let phase: String
    let observedAt: UInt64
    let boardHash: String?
}

private func persistVerifiedSnapshot(_ snapshot: BridgeSnapshot) {
    do {
        let runtimeDirectory = bridgeRuntimeDirectory()
        if FileManager.default.fileExists(atPath: runtimeDirectory.path) {
            let values = try runtimeDirectory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else {
                throw BridgeProtocolError.invalidPayload(".runtime 必须是普通目录")
            }
        }
        try FileManager.default.createDirectory(at: runtimeDirectory, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: runtimeDirectory.path)
        let target = runtimeDirectory.appendingPathComponent("jj-bridge-last-snapshot.json")
        let data = try JSONEncoder().encode(snapshot)
        try data.write(to: target, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
    } catch {
        fputs("无法保存最近一次已验证的 JJ 棋盘恢复种子：\(error.localizedDescription)\n", stderr)
    }
}

private struct PairingGrantFile: Encodable {
    let version = 1
    let port: UInt16
    let pairingToken: String
    let expiresAt: Date
    let pid: Int32
}

private func writePairingGrant(
    port: UInt16,
    pairingToken: String,
    expiresAt: Date
) throws -> URL {
    let runtimeDirectory = bridgeRuntimeDirectory()
    if FileManager.default.fileExists(atPath: runtimeDirectory.path) {
        let values = try runtimeDirectory.resourceValues(
            forKeys: [.isDirectoryKey, .isSymbolicLinkKey]
        )
        guard values.isDirectory == true, values.isSymbolicLink != true else {
            throw NSError(
                domain: "JJBridge",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: ".runtime 必须是普通目录"]
            )
        }
    }
    try FileManager.default.createDirectory(
        at: runtimeDirectory,
        withIntermediateDirectories: true
    )
    try FileManager.default.setAttributes(
        [.posixPermissions: 0o700],
        ofItemAtPath: runtimeDirectory.path
    )
    let target = runtimeDirectory.appendingPathComponent("jj-bridge-pairing.json")
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let data = try encoder.encode(PairingGrantFile(
        port: port,
        pairingToken: pairingToken,
        expiresAt: expiresAt,
        pid: ProcessInfo.processInfo.processIdentifier
    ))
    try data.write(to: target, options: .atomic)
    try FileManager.default.setAttributes(
        [.posixPermissions: 0o600],
        ofItemAtPath: target.path
    )
    return target
}

private final class ListenerStartupLatch: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var outcome: Result<Void, Error>?

    func complete(_ result: Result<Void, Error>) {
        lock.lock()
        defer { lock.unlock() }
        guard outcome == nil else { return }
        outcome = result
        semaphore.signal()
    }

    func wait(timeout: TimeInterval) throws {
        guard semaphore.wait(timeout: .now() + timeout) == .success else {
            throw NSError(
                domain: "JJBridge.Listener",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "等待 WebSocket 监听就绪超时（\(Int(timeout)) 秒）"]
            )
        }
        lock.lock()
        let result = outcome
        lock.unlock()
        guard let result else {
            throw NSError(
                domain: "JJBridge.Listener",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "WebSocket 监听状态未返回"]
            )
        }
        try result.get()
    }
}

final class LocalWebSocketServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "chuhe.jj-bridge.network")
    private let visualSnapshotTaskLock = NSLock()
    private var visualSnapshotProcessingTask: Task<Void, Never>?
    private let sessionController: BridgeSessionController
    private let testFixture: Bool
    private let testCloseDelayNanoseconds: UInt64
    private let moveExecutionBudget: JJMoveExecutionBudget
    private let readOnly: Bool
    private let automaticRematchEnabled: Bool
    private let initialBoard: [String?]?
    private let initialSideToMove: String
    private var listener: NWListener?
    private var activeConnection: NWConnection?
    private var pendingConnection: NWConnection?
    private var closingConnections = Set<ObjectIdentifier>()
    private var readyConnections = Set<ObjectIdentifier>()
    private var lastPongMilliseconds: [ObjectIdentifier: UInt64] = [:]
    private var visualCapture: JJVisualWindowCapture?
    private var pairingGrantURL: URL?
    private let visualStatusLock = NSLock()
    private var didLogFirstVisualSnapshot = false
    private let inputDriver = ProcessInfo.processInfo.environment["JJ_INPUT_DRIVER"] ?? "applescript"
    private lazy var moveRunner: JJMoveCommandRunner = {
        let poster: any JJMouseEventPosting = inputDriver == "applescript"
            ? JJAppleScriptMousePoster()
            : JJComputerUseMousePoster()
        return JJMoveCommandRunner(
            mouseController: JJMouseController(
                poster: poster,
                permissionCheck: { true },
                onClickSent: { [inputDriver] point in
                    let eventName = inputDriver == "applescript"
                        ? "JJ_APPLESCRIPT_CLICK_SENT"
                        : "JJ_COMPUTER_USE_CLICK_SENT"
                    fputs(
                        "\(eventName) screen=(\(String(format: "%.1f", point.x)),\(String(format: "%.1f", point.y))) status=accepted_not_game_confirmed\n",
                        stderr
                    )
                    fflush(stderr)
                }
            )
        )
    }()

    init(
        sessionController: BridgeSessionController,
        testFixture: Bool,
        testCloseDelayNanoseconds: UInt64 = 0,
        maximumConfirmedMoves: Int = 0,
        readOnly: Bool = false,
        initialBoard: [String?]? = nil,
        initialSideToMove: String = "red"
    ) {
        self.sessionController = sessionController
        self.testFixture = testFixture
        self.testCloseDelayNanoseconds = testCloseDelayNanoseconds
        self.moveExecutionBudget = JJMoveExecutionBudget(maximumConfirmedMoves: maximumConfirmedMoves)
        self.readOnly = readOnly
        self.automaticRematchEnabled = !readOnly && !testFixture && maximumConfirmedMoves == 0
        self.initialBoard = initialBoard
        self.initialSideToMove = initialSideToMove
    }

    func start(port: UInt16) throws {
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else {
            throw NSError(domain: "JJBridge", code: 1, userInfo: [NSLocalizedDescriptionKey: "端口无效"])
        }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host("127.0.0.1"), port: endpointPort)
        let webSocket = NWProtocolWebSocket.Options()
        webSocket.autoReplyPing = true
        webSocket.maximumMessageSize = BridgeProtocol.maximumMessageBytes
        parameters.defaultProtocolStack.applicationProtocols.insert(webSocket, at: 0)

        // `requiredLocalEndpoint` already supplies both the loopback host and
        // port. Passing `on:` as well asks Network.framework to reconcile two
        // listener endpoints and fails with NWError 22 on macOS.
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        let startup = ListenerStartupLatch()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                print("WebSocket 已监听 ws://127.0.0.1:\(port)")
                fflush(stdout)
                startup.complete(.success(()))
            case .failed(let error):
                fputs("WebSocket 监听失败：\(error)\n", stderr)
                startup.complete(.failure(error))
            case .cancelled:
                print("WebSocket 服务已停止")
                startup.complete(.failure(NSError(
                    domain: "JJBridge.Listener",
                    code: 3,
                    userInfo: [NSLocalizedDescriptionKey: "WebSocket 监听在就绪前被取消"]
                )))
            default:
                break
            }
        }
        self.listener = listener
        listener.start(queue: queue)
        do {
            try startup.wait(timeout: 10)
        } catch {
            listener.cancel()
            self.listener = nil
            throw NSError(
                domain: "JJBridge.Listener",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "无法在 127.0.0.1:\(port) 启动 WebSocket：\(error.localizedDescription)"]
            )
        }
    }

    func usePairingGrant(at url: URL) {
        queue.async { [weak self] in
            self?.pairingGrantURL = url
        }
    }

    private func accept(_ connection: NWConnection) {
        queue.async { [weak self] in
            guard let self else { connection.cancel(); return }
            print("JJ_WS_ACCEPTED endpoint=\(connection.endpoint)")
            fflush(stdout)
            if let activeConnection = self.activeConnection {
                let activeID = ObjectIdentifier(activeConnection)
                if !self.readyConnections.contains(activeID) {
                    fputs("JJ_WS_QUEUE_REPLACEMENT endpoint=\(connection.endpoint) active=\(activeConnection.endpoint)\n", stderr)
                    fflush(stderr)
                    if let pendingConnection = self.pendingConnection {
                        pendingConnection.cancel()
                    }
                    self.pendingConnection = connection
                    // Let the session actor finish closing the old transport
                    // before opening the replacement. Directly replacing an
                    // upgrading socket raced connectionOpened() and caused
                    // the next valid client to be rejected as already active.
                    self.close(activeConnection, reason: "替换未完成握手的连接")
                    return
                }
                if self.closingConnections.contains(activeID), self.pendingConnection == nil {
                    self.pendingConnection = connection
                    if self.testFixture {
                        print("JJ_BRIDGE_TEST_PENDING_ACCEPTED")
                        fflush(stdout)
                    }
                } else {
                    fputs("JJ_WS_REJECTED endpoint=\(connection.endpoint) reason=active_connection_in_progress active=\(activeConnection.endpoint)\n", stderr)
                    fflush(stderr)
                    connection.cancel()
                }
                return
            }
            self.activate(connection)
        }
    }

    private func activate(_ connection: NWConnection) {
        guard activeConnection == nil else {
            connection.cancel()
            return
        }
        activeConnection = connection
        let connectionID = ObjectIdentifier(connection)
        print("JJ_WS_ACTIVATING endpoint=\(connection.endpoint)")
        fflush(stdout)
        // Install the state observer before any asynchronous session work.
        // Network.framework can report a fast failure while the actor hop is
        // in flight; observing only afterwards hid the actual handshake error.
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .setup:
                print("JJ_WS_STATE setup endpoint=\(connection.endpoint)")
            case .preparing:
                print("JJ_WS_STATE preparing endpoint=\(connection.endpoint)")
            case .waiting(let error):
                fputs("JJ_WS_WAITING endpoint=\(connection.endpoint) error=\(error.localizedDescription)\n", stderr)
                fflush(stderr)
            case .ready:
                self.readyConnections.insert(connectionID)
                self.lastPongMilliseconds[connectionID] = DispatchTime.now().uptimeNanoseconds / 1_000_000
                print("JJ_WS_READY endpoint=\(connection.endpoint)")
                fflush(stdout)
                self.scheduleHeartbeat(for: connection)
                self.receiveNextMessage(from: connection)
            case .failed(let error):
                fputs("JJ_WS_FAILED endpoint=\(connection.endpoint) error=\(error.localizedDescription)\n", stderr)
                fflush(stderr)
                self.close(connection, reason: error.localizedDescription)
            case .cancelled:
                print("JJ_WS_CANCELLED endpoint=\(connection.endpoint)")
                self.close(connection, reason: "连接已关闭")
            @unknown default:
                fputs("JJ_WS_UNKNOWN_STATE endpoint=\(connection.endpoint)\n", stderr)
                fflush(stderr)
            }
        }
        Task {
            do {
                print("JJ_WS_SESSION_OPEN_BEGIN endpoint=\(connection.endpoint)")
                fflush(stdout)
                try await sessionController.connectionOpened()
                print("JJ_WS_SESSION_OPEN_OK endpoint=\(connection.endpoint)")
                fflush(stdout)
                queue.async {
                    guard self.isCurrent(connection) else {
                        connection.cancel()
                        return
                    }
                    connection.start(queue: self.queue)
                    print("JJ_WS_START_CALLED endpoint=\(connection.endpoint)")
                    fflush(stdout)
                }
            } catch {
                fputs("JJ_WS_SESSION_OPEN_FAILED endpoint=\(connection.endpoint) error=\(error.localizedDescription)\n", stderr)
                fflush(stderr)
                close(connection, reason: error.localizedDescription)
            }
        }
        queue.asyncAfter(deadline: .now() + 60) { [weak self] in
            guard let self,
                  self.activeConnection === connection,
                  !self.readyConnections.contains(connectionID) else { return }
            fputs("JJ_WS_HANDSHAKE_TIMEOUT endpoint=\(connection.endpoint) elapsedMs=60000 state=\(connection.state)\n", stderr)
            fflush(stderr)
            self.close(connection, reason: "WebSocket upgrade 60 秒内未完成")
        }
    }

    private func promotePendingConnection() {
        guard activeConnection == nil, let pendingConnection else { return }
        self.pendingConnection = nil
        activate(pendingConnection)
    }

    private func rejectPendingConnection() {
        guard let pendingConnection else { return }
        self.pendingConnection = nil
        pendingConnection.cancel()
    }

    private func receiveNextMessage(from connection: NWConnection) {
        queue.async { [weak self] in
            guard let self, self.isCurrent(connection) else { return }
            connection.receiveMessage { [weak self] data, context, _, error in
                guard let self else { return }
                if let error {
                    self.close(connection, reason: error.localizedDescription)
                    return
                }
                let webSocketMetadata = context?
                    .protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
                switch webSocketMetadata?.opcode {
                case .close:
                    self.close(connection, reason: "客户端关闭连接")
                    return
                case .binary:
                    self.close(connection, reason: "不支持二进制 WebSocket 消息")
                    return
                case .ping:
                    // Network.framework auto-replies to peer pings.
                    self.receiveNextMessage(from: connection)
                    return
                case .pong:
                    self.lastPongMilliseconds[ObjectIdentifier(connection)] =
                        DispatchTime.now().uptimeNanoseconds / 1_000_000
                    print("JJ_WS_PONG endpoint=\(connection.endpoint)")
                    fflush(stdout)
                    self.receiveNextMessage(from: connection)
                    return
                default:
                    break
                }
                guard let data, !data.isEmpty else {
                    self.close(connection, reason: "收到空消息")
                    return
                }
                Task {
                    do {
                        let incoming = try BridgeEnvelope.decode(data)
                        let detail = incoming.payload?.reason.map { " reason=\($0)" } ?? ""
                        print("JJ_WS_RECEIVE type=\(incoming.type) sequence=\(incoming.sequence)\(detail)")
                        if incoming.type == "chess.move", let payload = incoming.payload {
                            print("JJ_WS_CHESS_MOVE_PAYLOAD gameID=\(payload.gameID ?? "nil") mover=\(payload.mover ?? "nil") from=\(payload.from ?? "nil") to=\(payload.to ?? "nil") beforeHash=\(payload.beforeHash ?? "nil") expectedAfterHash=\(payload.expectedAfterHash ?? "nil") requestId=\(payload.requestId ?? "nil")")
                        }
                        fflush(stdout)
                        guard await self.isCurrent(connection) else { return }
                        let responses = try await self.sessionController.handleIncoming(data)
                        guard await self.isCurrent(connection) else { return }
                        if incoming.type == "hello" {
                            self.consumePairingGrant()
                            print("JJ_BRIDGE_PAIRED")
                            fflush(stdout)
                        }
                        if incoming.type == "chess.move" {
                            if self.readOnly {
                                let move = incoming.payload
                                print(
                                    "JJ_READ_ONLY_MOVE_SUPPRESSED sequence=\(incoming.sequence) request=\(move?.requestId ?? "unknown") mover=\(move?.mover ?? "unknown") move=\(move?.from ?? "?")-\(move?.to ?? "?") beforeHash=\(move?.beforeHash ?? "unknown") expectedAfterHash=\(move?.expectedAfterHash ?? "unknown") reason=mouse-input-disabled"
                                )
                                fflush(stdout)
                                if let paused = try? await self.sessionController.pause(reason: "read-only-ai-move-observed") {
                                    self.send(paused, over: connection)
                                }
                            } else {
                                try await self.writeMoveCommand(incoming)
                            }
                        }
                        for response in responses {
                            self.send(response, over: connection)
                        }
                        if incoming.type == "jj.recheck", let gameID = incoming.payload?.gameID,
                           let response = responses.first, try BridgeEnvelope.decode(response).payload?.reason == "checking" {
                            self.visualCapture?.requestCurrentGameRead(gameID: gameID)
                        }
#if DEBUG
                        if self.testFixture && incoming.type == "hello" {
                            let snapshot = try Self.testSnapshot()
                            guard await self.isCurrent(connection) else { return }
                            let fullSync = try await self.sessionController.acceptSnapshot(snapshot)
                            guard await self.isCurrent(connection) else { return }
                            for message in fullSync {
                                self.send(message, over: connection)
                            }
                        }
#endif
                        guard await self.isCurrent(connection) else { return }
                        self.receiveNextMessage(from: connection)
                    } catch {
                        guard await self.isCurrent(connection) else { return }
                        fputs("拒绝 WebSocket 消息：\(error.localizedDescription)\n", stderr)
                        self.close(connection, reason: error.localizedDescription)
                    }
                }
            }
        }
    }

    private func send(_ data: Data, over connection: NWConnection) {
        let outgoingType = try? BridgeEnvelope.decode(data).type
        queue.async { [weak self] in
            guard let self, self.isCurrent(connection) else { return }
            let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
            let context = NWConnection.ContentContext(identifier: "chuhe-jj-bridge-text", metadata: [metadata])
            connection.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { [weak self] error in
                if let error, let self {
                    self.close(connection, reason: error.localizedDescription)
                } else if outgoingType == "session.ready" {
                    print("JJ_BRIDGE_SYNC_READY")
                    fflush(stdout)
                }
            })
        }
    }

    private func isCurrent(_ connection: NWConnection) -> Bool {
        activeConnection === connection && !closingConnections.contains(ObjectIdentifier(connection))
    }

    private func isCurrent(_ connection: NWConnection) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                continuation.resume(returning: self?.isCurrent(connection) ?? false)
            }
        }
    }

    /// Keep the loopback WebSocket active and detect half-open connections.
    /// Browsers automatically answer WebSocket control pings with pongs.
    private func scheduleHeartbeat(for connection: NWConnection) {
        let identifier = ObjectIdentifier(connection)
        let workItem = DispatchWorkItem { [weak self] in
            guard let self,
                  self.isCurrent(connection),
                  self.readyConnections.contains(identifier) else { return }
            let now = DispatchTime.now().uptimeNanoseconds / 1_000_000
            let lastPong = self.lastPongMilliseconds[identifier] ?? now
            if now >= lastPong, now - lastPong > 30_000 {
                fputs("JJ_WS_HEARTBEAT_TIMEOUT endpoint=\(connection.endpoint) lastPongAgeMs=\(now - lastPong)\n", stderr)
                fflush(stderr)
                self.close(connection, reason: "WebSocket 心跳 30 秒未收到 pong")
                return
            }
            let metadata = NWProtocolWebSocket.Metadata(opcode: .ping)
            print("JJ_WS_PING endpoint=\(connection.endpoint)")
            fflush(stdout)
            let context = NWConnection.ContentContext(
                identifier: "chuhe-jj-bridge-heartbeat",
                metadata: [metadata]
            )
            connection.send(
                content: Data(),
                contentContext: context,
                isComplete: true,
                completion: .contentProcessed { [weak self] error in
                guard let self, let error else { return }
                self.close(connection, reason: "WebSocket 心跳发送失败：\(error.localizedDescription)")
                }
            )
            self.scheduleHeartbeat(for: connection)
        }
        queue.asyncAfter(deadline: .now() + 10, execute: workItem)
    }

    private func close(_ connection: NWConnection, reason: String) {
        queue.async { [weak self] in
            guard let self, self.activeConnection === connection else { return }
            let identifier = ObjectIdentifier(connection)
            guard self.closingConnections.insert(identifier).inserted else { return }
            if self.testFixture {
                print("JJ_BRIDGE_TEST_CLOSE_STARTED")
                fflush(stdout)
            }
            Task {
                if self.testCloseDelayNanoseconds > 0 {
                    try? await Task.sleep(nanoseconds: self.testCloseDelayNanoseconds)
                }
                await self.sessionController.connectionClosed()
                self.queue.async {
                    guard self.activeConnection === connection else {
                        self.closingConnections.remove(identifier)
                        connection.cancel()
                        return
                    }
                    self.activeConnection = nil
                    self.readyConnections.remove(identifier)
                    self.lastPongMilliseconds.removeValue(forKey: identifier)
                    self.closingConnections.remove(identifier)
                    connection.cancel()
                    print("WebSocket 连接关闭：\(reason)；会话已暂停，重连后必须全量同步。")
                    self.promotePendingConnection()
                }
            }
        }
    }

    func startSnapshotInput() {
        DispatchQueue(label: "chuhe.jj-bridge.stdin").async { [weak self] in
            while let line = readLine() {
                self?.handleSnapshotInput(line)
            }
            fputs("快照输入已结束；保留最后有效快照，不再接受新的棋盘更新。\n", stderr)
        }
    }

    func startVisualInput(
        windowTitle: String = "JJ象棋",
        framesPerSecond: Int = 60
    ) {
        guard JJVisualWindowCapture.hasScreenCapturePermission()
                || (ProcessInfo.processInfo.environment["JJ_DESKTOP_OPEN"] != "1"
                    && JJVisualWindowCapture.requestScreenCapturePermission()) else {
            fputs("无法启动视觉读取：需要 macOS 屏幕录制权限。\n", stderr)
            return
        }
        let capture = JJVisualWindowCapture(
            framesPerSecond: framesPerSecond,
            // 2 frames (33ms at 60 FPS) can lock onto an in-flight piece
            // animation or selection glow. Require ~133ms of identical
            // board signatures before interpreting a move.
            stabilityFrames: 8,
            initialBoard: initialBoard,
            initialSideToMove: initialSideToMove,
            detectOpeningReset: automaticRematchEnabled,
            onSnapshot: { [weak self] snapshots in
                self?.enqueueVisualSnapshots(snapshots)
            },
            onError: { [weak self] error in
                fputs("视觉读取错误：\(error.localizedDescription)\n", stderr)
                guard let visualError = error as? JJVisualBoardReaderError,
                      case .lowConfidenceDiagnostic(let detail) = visualError,
                      detail.hasPrefix("recognitionConsensus=failed") || detail.hasPrefix("singleMove=failed") else { return }
                self?.recordVisualStall()
            }
        )
        visualCapture = capture
        if automaticRematchEnabled { startRematchMonitoring(windowTitle: windowTitle) }
        Task {
            do {
                try await capture.start(windowTitle: windowTitle)
                print("JJ 视觉读取已启动：窗口“\(windowTitle)”、目标 \(framesPerSecond) FPS。")
                fflush(stdout)
            } catch {
                fputs("无法启动视觉读取：\(error.localizedDescription)\n", stderr)
            }
        }
    }

    /// Separate, low-rate result-page observation. It does not participate
    /// in Paddi classification or alter the verified 90-square board.
    private func startRematchMonitoring(windowTitle: String) {
        Task { [weak self] in
            var previous: JJRematchDetector.Observation?
            var logged = false
            while let self, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let snapshot = await self.moveRunner.latestSnapshot() else { continue }
                if self.visualCapture?.hasDetectedOpeningReset() == true {
                    if await self.moveExecutionBudget.markResultScreen() {
                        self.publishRematchEvidence(gameID: snapshot.gameID, kind: "opening")
                        if !logged {
                            print("JJ_OPENING_RESET_READY gameID=\(snapshot.gameID)")
                            fflush(stdout)
                            logged = true
                        }
                    }
                    continue
                }
                let observation = try? await JJRematchDetector.observe(windowTitle: windowTitle)
                if let observation, let previous, observation.agrees(with: previous),
                   await self.moveExecutionBudget.markResultScreen() {
                    self.publishRematchEvidence(gameID: snapshot.gameID)
                    if !logged {
                        print("JJ_REMATCH_READY gameID=\(snapshot.gameID)")
                        fflush(stdout)
                        logged = true
                    }
                }
                previous = observation
            }
        }
    }

    private func recordVisualStall() {
        let frameObservedAt = DispatchTime.now().uptimeNanoseconds / 1_000_000
        Task { [weak self] in
            guard let self, let snapshot = await self.moveRunner.latestSnapshot(),
                  snapshot.observedAt < frameObservedAt else { return }
            self.writeVisualEvidence(name: "jj-visual-stall.json", fields: [
                "gameID": snapshot.gameID, "frameObservedAt": frameObservedAt
            ])
        }
    }

    private func publishRematchEvidence(gameID: String, kind: String = "result") {
        writeVisualEvidence(name: "jj-rematch-ready.json", fields: ["gameID": gameID, "kind": kind])
    }

    private func writeVisualEvidence(name: String, fields: [String: Any]) {
        let directory = bridgeRuntimeDirectory()
        guard let values = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              values.isDirectory == true, values.isSymbolicLink != true else { return }
        let target = directory.appendingPathComponent(name)
        var payload = fields
        payload["pid"] = ProcessInfo.processInfo.processIdentifier
        payload["observedAt"] = Date().timeIntervalSince1970
        let data = try? JSONSerialization.data(withJSONObject: payload)
        guard let data else { return }
        do {
            try data.write(to: target, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        } catch {
            fputs("JJ_VISUAL_EVIDENCE_FAILED name=\(name) \(error.localizedDescription)\n", stderr)
        }
    }

    /// Capture callbacks are serial, but Tasks created from callbacks are not.
    /// Chain them so a derived intermediate board can never be overtaken by
    /// its final fast-reply board while crossing the actor boundary.
    private func enqueueVisualSnapshots(_ snapshots: [BridgeSnapshot]) {
        guard !snapshots.isEmpty else { return }
        visualSnapshotTaskLock.withLock {
            let previous = visualSnapshotProcessingTask
            visualSnapshotProcessingTask = Task { [weak self] in
                await previous?.value
                guard let self else { return }
                for snapshot in snapshots {
                    let shouldLogReady = self.visualStatusLock.withLock { () -> Bool in
                        guard !self.didLogFirstVisualSnapshot else { return false }
                        self.didLogFirstVisualSnapshot = true
                        return true
                    }
                    if shouldLogReady {
                        print("JJ_VISUAL_BOARD_READY gameID=\(snapshot.gameID) boardHash=\(snapshot.boardHash)")
                        fflush(stdout)
                    }
                    do {
                        let messages = try await self.sessionController.acceptSnapshot(snapshot)
                        print("JJ_VISUAL_SNAPSHOT_ACCEPTED gameID=\(snapshot.gameID) sideToMove=\(snapshot.sideToMove) boardHash=\(snapshot.boardHash) messages=\(messages.count)")
                        fflush(stdout)
                        // Persist only full-board snapshots already accepted
                        // by the visual reader/session. A restarted Bridge can
                        // use this as a seed, but Paddi must re-recognize all
                        // 90 squares before the position is trusted again.
                        if !self.testFixture { persistVerifiedSnapshot(snapshot) }
                        guard let connection = await self.activeConnectionForSnapshot() else {
                            continue
                        }
                        for message in messages { self.send(message, over: connection) }
                        print("JJ_VISUAL_SNAPSHOT_SENT gameID=\(snapshot.gameID) sideToMove=\(snapshot.sideToMove) boardHash=\(snapshot.boardHash) messages=\(messages.count)")
                        fflush(stdout)
                    } catch {
                        fputs("视觉快照发布失败：\(error.localizedDescription)\n", stderr)
                    }
                }
                // Stage the final board before resolving an AI-move waiter;
                // otherwise a one-move budget can pause between the AI ply
                // and the already-observed opponent reply.
                await self.moveRunner.updateSnapshots(snapshots)
            }
        }
    }

    private func handleSnapshotInput(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        do {
            let input = try JSONDecoder().decode(SnapshotInputLine.self, from: Data(trimmed.utf8))
            guard input.type == "snapshot" else {
                throw BridgeProtocolError.invalidPayload("stdin 输入类型必须是 snapshot")
            }
            let boardHash = input.board.map { $0 ?? "." }.joined() + ":" + input.sideToMove
            if let suppliedHash = input.boardHash, suppliedHash != boardHash {
                throw BridgeProtocolError.invalidSnapshot("boardHash 与快照内容不一致")
            }
            let snapshot = try BridgeSnapshot(
                gameID: input.gameID,
                board: input.board,
                sideToMove: input.sideToMove,
                phase: input.phase,
                observedAt: input.observedAt,
                boardHash: boardHash
            )
            Task {
                do {
                    await self.moveRunner.updateSnapshot(snapshot)
                    let messages = try await self.sessionController.acceptSnapshot(snapshot)
                    guard let connection = await self.activeConnectionForSnapshot() else {
                        return
                    }
                    guard !messages.isEmpty else { return }
                    for message in messages {
                        self.send(message, over: connection)
                    }
                } catch {
                    fputs("拒绝快照输入：\(error.localizedDescription)\n", stderr)
                }
            }
        } catch {
            fputs("拒绝快照输入：\(error.localizedDescription)\n", stderr)
        }
    }

    private func activeConnectionForSnapshot() async -> NWConnection? {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self, let connection = self.activeConnection, self.isCurrent(connection) else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: connection)
            }
        }
    }

    private func consumePairingGrant() {
        queue.async { [weak self] in
            guard let self, let url = self.pairingGrantURL else { return }
            try? FileManager.default.removeItem(at: url)
            self.pairingGrantURL = nil
        }
    }

    private func writeMoveCommand(_ incoming: BridgeEnvelope) async throws {
        guard let payload = incoming.payload,
              let requestId = payload.requestId,
              let gameID = payload.gameID,
              let mover = payload.mover,
              let from = payload.from,
              let to = payload.to,
              let beforeHash = payload.beforeHash,
              let expectedAfterHash = payload.expectedAfterHash else {
            throw BridgeProtocolError.invalidPayload("chess.move 缺少命令字段")
        }
        let command = JJMoveCommand(
            type: "jj.move",
            requestId: requestId,
            gameID: gameID,
            mover: mover,
            from: from,
            to: to,
            beforeHash: beforeHash,
            expectedAfterHash: expectedAfterHash
        )
        let data = try JSONEncoder().encode(command)
        guard let encoded = String(data: data, encoding: .utf8) else {
            throw BridgeProtocolError.invalidPayload("无法编码鼠标落子命令")
        }
        print("JJ_BRIDGE_COMMAND \(encoded)")
        fflush(stdout)
        guard visualCapture != nil else { return }
        fputs("JJ_MOVE_TIMING request=\(command.requestId) stage=received monotonicMs=\(DispatchTime.now().uptimeNanoseconds / 1_000_000)\n", stderr)
        guard await moveExecutionBudget.beginMove() else {
            throw BridgeProtocolError.invalidPayload("真实落子预算已用尽或上一着仍在执行")
        }
        Task {
            await executeVisualMove(command)
        }
    }

    private func executeVisualMove(_ command: JJMoveCommand) async {
        do {
            guard let visualCapture else {
                throw JJVisualWindowCaptureError.streamUnavailable
            }
            let inputTarget = try visualCapture.mouseInputTarget()
            print("JJ_INPUT_TARGET driver=\(inputDriver) app=\(inputTarget.applicationID) ownerPID=\(inputTarget.processID) window=\(inputTarget.windowID) title=JJ象棋")
            fflush(stdout)
            let calibration = try visualCapture.mouseCalibration()
            let sourcePoint = try calibration.point(forICCS: command.from)
            let targetPoint = try calibration.point(forICCS: command.to)
            print(
                "JJ_\(inputDriver == "applescript" ? "APPLESCRIPT" : "COMPUTER_USE")_DISPATCH request=\(command.requestId) app=\(inputTarget.applicationID) move=\(command.from)-\(command.to) windowBoard=\(calibration.intersectionBounds) sourceScreen=(\(String(format: "%.1f", sourcePoint.x)),\(String(format: "%.1f", sourcePoint.y))) targetScreen=(\(String(format: "%.1f", targetPoint.x)),\(String(format: "%.1f", targetPoint.y))) confirmationTimeoutMs=\(JJMoveCommandRunner.defaultConfirmationTimeoutNanoseconds / 1_000_000)"
            )
            fflush(stdout)
            guard let before = await moveRunner.latestSnapshot(),
                  before.gameID == command.gameID,
                  before.boardHash == command.beforeHash else {
                throw JJMouseInputError.invalidCommand("落子前快照已过期或局面摘要不匹配")
            }

            // A slow ONNX inference is not a reason to end the linked game.
            // Retry transient capture/recognition freshness failures while the
            // command is still guaranteed not to have clicked anything.
            var preflight: BridgeSnapshot?
            var preflightAttempts = 0
            while preflight == nil {
                guard !(await moveExecutionBudget.hasResultScreen()) else {
                    throw JJMouseInputError.invalidCommand("JJ 已显示结算界面")
                }
                guard let current = await moveRunner.latestSnapshot(),
                      current.gameID == command.gameID,
                      current.boardHash == command.beforeHash else {
                    throw JJMouseInputError.invalidCommand("视觉复核重试期间棋盘局面已变化，拒绝执行旧着法")
                }
                do {
                    preflight = try await visualCapture.verifyCurrentPosition(expected: current)
                } catch {
                    guard Self.isRetryableVisualPreflightFailure(error) else { throw error }
                    preflightAttempts += 1
                    let delayMilliseconds = min(1_000, 150 * min(preflightAttempts, 7))
                    fputs(
                        "JJ_MOVE_PREFLIGHT_RETRY request=\(command.requestId) attempt=\(preflightAttempts) delayMs=\(delayMilliseconds) reason=\(error.localizedDescription) websocket=kept\n",
                        stderr
                    )
                    try await Task.sleep(nanoseconds: UInt64(delayMilliseconds) * 1_000_000)
                }
            }
            guard let preflight else {
                throw JJMouseInputError.invalidCommand("视觉复核未能建立可信的当前棋盘")
            }
            guard preflight.boardHash == command.beforeHash else {
                throw JJMouseInputError.invalidCommand("PaddiChess 落子前独立识别与 AI 预期局面不一致")
            }
            await moveRunner.updateSnapshot(preflight)
            print("JJ_MOVE_PREFLIGHT_VERIFIED request=\(command.requestId) boardHash=\(preflight.boardHash)")
            fflush(stdout)
            try visualCapture.expectMove(
                from: command.from,
                to: command.to,
                expectedAfterHash: command.expectedAfterHash
            )
            print("JJ_EXPECTED_MOVE_ARMED request=\(command.requestId) move=\(command.from)-\(command.to) mover=\(command.mover) expectedAfterHash=\(command.expectedAfterHash)")
            fflush(stdout)
            guard !(await moveExecutionBudget.hasResultScreen()) else {
                throw JJMouseInputError.invalidCommand("JJ 已显示结算界面")
            }
            let confirmed = try await moveRunner.submit(
                command: command,
                calibration: calibration,
                target: inputTarget
            )
            print(
                "JJ 视觉落子已确认：\(command.from)-\(command.to)，棋盘摘要 \(confirmed.boardHash)。"
            )
            fflush(stdout)
            let moveLimitReached = await moveExecutionBudget.finishMove(confirmed: true)
            if moveLimitReached {
                print("JJ_MOVE_LIMIT_REACHED confirmed=\(await moveExecutionBudget.confirmedMoveCount())；已完成棋盘同步，暂停联动以等待人工检查。")
                fflush(stdout)
                if let connection = await activeConnectionForSnapshot(),
                   let paused = try? await sessionController.pause(reason: "move-limit-reached") {
                    send(paused, over: connection)
                }
            }
        } catch {
            _ = await moveExecutionBudget.finishMove(confirmed: false)
            visualCapture?.cancelExpectedMove()
            fputs("JJ 视觉落子暂停：request=\(command.requestId) move=\(command.from)-\(command.to) error=\(error.localizedDescription)\n", stderr)
            // A failed visual confirmation is a game-state fault, not a
            // transport fault. Pause the protocol session and keep the
            // WebSocket alive so the browser can report the real cause
            // instead of entering a reconnect/full-sync loop.
            if let connection = await activeConnectionForSnapshot(),
               let paused = try? await sessionController.pause(reason: "visual-move-failed") {
                send(paused, over: connection)
            }
        }
    }

    private static func isRetryableVisualPreflightFailure(_ error: Error) -> Bool {
        let detail = error.localizedDescription
        return detail.contains("preflight=failed reason=stale_capture")
            || detail.contains("preflight=failed reason=stale_before_recognition")
            || detail.contains("preflight=failed reason=fresh_check_expired")
            || detail.contains("preflight=failed reason=live_frame_changed_during_recognition")
            || detail.contains("preflight=failed reason=live_board_changed")
            || detail.contains("preflight=failed reason=reader_snapshot_mismatch")
            || detail.contains("paddiRecognition=lowConfidence")
            || detail.contains("棋子视觉识别置信度不足")
            || detail.contains("无法从 JJ 窗口取得新鲜的落子前复核画面")
    }

#if DEBUG
    private static func testSnapshot() throws -> BridgeSnapshot {
        var board = Array<String?>(repeating: nil, count: 90)
        let backRank = Array("rheakaehr").map(String.init)
        for file in 0..<9 {
            board[file] = backRank[file]
            board[81 + file] = backRank[file].uppercased()
        }
        for file in [1, 7] {
            board[18 + file] = "c"
            board[63 + file] = "C"
        }
        for file in [0, 2, 4, 6, 8] {
            board[27 + file] = "p"
            board[54 + file] = "P"
        }
        let boardHash = board.map { $0 ?? "." }.joined() + ":red"
        return try BridgeSnapshot(
            gameID: "integration-fixture",
            board: board,
            sideToMove: "red",
            phase: "playing",
            observedAt: 1,
            boardHash: boardHash
        )
    }
#endif
}

func argumentValue(after name: String, default defaultValue: String) -> String {
    guard let index = CommandLine.arguments.firstIndex(of: name),
          CommandLine.arguments.indices.contains(index + 1) else { return defaultValue }
    return CommandLine.arguments[index + 1]
}

_ = NSApplication.shared

let portValue = argumentValue(after: "--port", default: "8765")
guard let port = UInt16(portValue), port >= 1024 else {
    fputs("用法：jj-bridge [--port 1024-65535] [--jj-side red|black] [--visual] [--visual-fps 15-60] [--window-title JJ象棋]\n", stderr)
    exit(2)
}

let jjUserSide = argumentValue(after: "--jj-side", default: "red")
guard let mapping = try? ChessSideMapping(jjUserSide: jjUserSide) else {
    fputs("参数 --jj-side 必须是 red 或 black。\n", stderr)
    exit(2)
}

let maximumConfirmedMovesValue = argumentValue(after: "--max-confirmed-moves", default: "0")
guard let maximumConfirmedMoves = Int(maximumConfirmedMovesValue), (0...100_000).contains(maximumConfirmedMoves) else {
    fputs("参数 --max-confirmed-moves 必须是 0–100000 的整数；默认 0 表示不限，正数表示确认 N 着后暂停。\n", stderr)
    exit(2)
}

let readOnly = CommandLine.arguments.contains("--read-only")
let snapshotInput = CommandLine.arguments.contains("--snapshot-input")
let initialSideToMove = argumentValue(after: "--initial-side", default: "red")
guard initialSideToMove == "red" || initialSideToMove == "black" else {
    fputs("参数 --initial-side 必须是 red 或 black。\n", stderr)
    exit(2)
}
let initialBoardValue = argumentValue(after: "--initial-board", default: "")
let initialBoard: [String?]?
if initialBoardValue.isEmpty {
    initialBoard = nil
} else {
    let allowed = Set("rheakcpRHEAKCP.".map(String.init))
    let cells = Array(initialBoardValue).map(String.init)
    guard cells.count == 90, cells.allSatisfy({ allowed.contains($0) }) else {
        fputs("参数 --initial-board 必须是由棋子编码及 . 组成的 90 字符棋盘。\n", stderr)
        exit(2)
    }
    let parsed = cells.map { $0 == "." ? nil : $0 }
    do {
        try JJVisualBoardReader.validateRecognizedBoard(parsed)
    } catch {
        fputs("参数 --initial-board 不是合法棋盘：\(error.localizedDescription)\n", stderr)
        exit(2)
    }
    initialBoard = parsed
}
if initialBoard == nil && CommandLine.arguments.contains("--initial-side") {
    fputs("指定 --initial-side 时必须同时提供 --initial-board。\n", stderr)
    exit(2)
}

let pairingToken = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
let expiresAt = Date().addingTimeInterval(300)
let coordinator = BridgeSessionCoordinator(pairingToken: pairingToken, pairingExpiresAt: expiresAt)
let sessionController = BridgeSessionController(coordinator: coordinator, mapping: mapping)
#if DEBUG
let testFixture = CommandLine.arguments.contains("--test-fixture")
let closeDelayMilliseconds = UInt64(argumentValue(after: "--test-close-delay-ms", default: "0")) ?? 0
let testCloseDelayNanoseconds = testFixture ? closeDelayMilliseconds * 1_000_000 : 0
#else
let testFixture = false
let testCloseDelayNanoseconds: UInt64 = 0
#endif
let server = LocalWebSocketServer(
    sessionController: sessionController,
    testFixture: testFixture,
    testCloseDelayNanoseconds: testCloseDelayNanoseconds,
    maximumConfirmedMoves: maximumConfirmedMoves,
    readOnly: readOnly,
    initialBoard: initialBoard,
    initialSideToMove: initialSideToMove
)

do {
    try server.start(port: port)
#if DEBUG
    print("一次性配对令牌（5 分钟有效）：\(pairingToken)")
#else
    print("一次性配对令牌已写入权限 0600 的本地配对文件（有效 5 分钟；不写入日志）")
#endif
    print("执方映射：JJ \(mapping.jjUserSide) → Chess 用户 \(mapping.chessUserSide)，Chess AI \(mapping.chessAISide)")
    print(maximumConfirmedMoves == 0
        ? "真实落子上限：不限（按 JJ 棋盘摘要逐步确认）"
        : "本次真实落子上限：\(maximumConfirmedMoves) 着（按 JJ 棋盘摘要确认后计数）")
    let inputModeDescription: String
    if readOnly {
        inputModeDescription = "只读（AI 着法将被记录并暂停，不发送鼠标点击）"
    } else if ProcessInfo.processInfo.environment["JJ_INPUT_DRIVER"] == "applescript" {
        inputModeDescription = "JXA + CoreGraphics（System Events 校验微信窗口，系统级鼠标移动/点击；受落子预算和 500ms 复核保护）"
    } else {
        inputModeDescription = "Computer Use 应用内点击（受落子预算和 500ms 复核保护）"
    }
    print("输入模式：\(inputModeDescription)")
    if let initialBoard {
        print("视觉恢复 seed：pieces=\(initialBoard.compactMap { $0 }.count) sideToMove=\(initialSideToMove)；首帧仍需 Paddi 全盘识别验证")
    }
    if CommandLine.arguments.contains("--visual") || snapshotInput {
        do {
            let grant = try writePairingGrant(
                port: port,
                pairingToken: pairingToken,
                expiresAt: expiresAt
            )
            server.usePairingGrant(at: grant)
            print("配对信息已写入：\(grant.path)")
        } catch {
            fputs("无法写入自动配对信息；仍可手工粘贴令牌：\(error.localizedDescription)\n", stderr)
        }
    }
    fflush(stdout)
#if DEBUG
    if testFixture {
        print("Debug 测试夹具已启用：只发送固定初始棋盘，不执行鼠标操作。")
    } else if !CommandLine.arguments.contains("--visual") || snapshotInput {
        server.startSnapshotInput()
        print("等待 stdin 快照 JSON；校验通过后才向 Chess 发布棋盘。")
    }
#else
    if !CommandLine.arguments.contains("--visual") || snapshotInput {
        server.startSnapshotInput()
        print("等待 stdin 快照 JSON；校验通过后才向 Chess 发布棋盘。")
    }
#endif
    if CommandLine.arguments.contains("--visual") {
        let visualFPS = Int(argumentValue(after: "--visual-fps", default: "60")) ?? 60
        let windowTitle = argumentValue(after: "--window-title", default: "JJ象棋")
        server.startVisualInput(
            windowTitle: windowTitle,
            framesPerSecond: visualFPS
        )
    }
    fflush(stdout)
    dispatchMain()
} catch {
    fputs("无法启动 JJ Bridge：\(error.localizedDescription)\n", stderr)
    exit(1)
}
