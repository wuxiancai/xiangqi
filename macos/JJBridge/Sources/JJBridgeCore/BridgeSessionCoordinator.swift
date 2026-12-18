import Foundation

public actor BridgeSessionCoordinator {
    public let sessionID: String

    private let pairingToken: String
    private let pairingExpiresAt: Date
    private var pairedClientID: String?
    private var reconnectToken: String?
    private var pairingConsumed = false
    private var connected = false
    private var paired = false
    private var synchronized = false
    private var paused = true
    private var stopped = false
    private var lastClientSequence: UInt64 = 0
    private var nextServerSequence: UInt64?
    private var currentSnapshot: BridgeSnapshot?
    private var pendingSyncHash: String?
    private var pendingMoveRequestID: String?

    public init(pairingToken: String, pairingExpiresAt: Date, sessionID: String = UUID().uuidString) {
        self.init(
            pairingToken: pairingToken,
            pairingExpiresAt: pairingExpiresAt,
            sessionID: sessionID,
            initialClientSequence: 0,
            initialServerSequence: 1
        )
    }

    init(
        pairingToken: String,
        pairingExpiresAt: Date,
        sessionID: String = UUID().uuidString,
        initialClientSequence: UInt64,
        initialServerSequence: UInt64
    ) {
        self.pairingToken = pairingToken
        self.pairingExpiresAt = pairingExpiresAt
        self.sessionID = sessionID
        self.lastClientSequence = initialClientSequence
        self.nextServerSequence = initialServerSequence
    }

    public func connectionOpened() throws {
        guard !stopped else { throw BridgeProtocolError.unsupportedMessage("session.stopped") }
        guard !connected else { throw BridgeProtocolError.invalidClient }
        connected = true
        paired = false
        synchronized = false
        paused = true
        pendingSyncHash = nil
        pendingMoveRequestID = nil
    }

    public func connectionClosed() {
        connected = false
        paired = false
        synchronized = false
        paused = true
        pendingSyncHash = nil
        pendingMoveRequestID = nil
    }

    public func pause(reason: String) throws -> Data {
        guard connected, paired else { throw BridgeProtocolError.notPaired }
        synchronized = false
        paused = true
        pendingSyncHash = nil
        pendingMoveRequestID = nil
        return try serverMessage(
            type: "session.paused",
            payload: BridgePayload(reason: reason)
        ).encoded()
    }

    public func receive(_ data: Data, now: Date = Date()) throws -> Data {
        do {
            let message = try BridgeEnvelope.decode(data)
            guard message.protocolVersion == BridgeProtocol.currentVersion else {
                throw BridgeProtocolError.unsupportedVersion(message.protocolVersion)
            }

            if message.type == "hello" {
                return try handleHello(message, now: now).encoded()
            }

            guard connected, paired else { throw BridgeProtocolError.notPaired }
            guard message.sessionID == sessionID else { throw BridgeProtocolError.sessionMismatch }
            guard lastClientSequence < UInt64.max else { throw BridgeProtocolError.sequenceExhausted }
            let expectedSequence = lastClientSequence + 1
            guard message.sequence == expectedSequence else { throw BridgeProtocolError.staleSequence }

            switch message.type {
            case "sync.ack":
                guard let expectedHash = pendingSyncHash,
                      message.payload?.boardHash == expectedHash else {
                    throw BridgeProtocolError.fullSyncRequired
                }
                lastClientSequence = message.sequence
                pendingSyncHash = nil
                synchronized = true
                paused = false
                return try serverMessage(
                    type: "session.ready",
                    payload: BridgePayload(boardHash: expectedHash, reason: "full-sync-confirmed")
                ).encoded()

            case "jj.recheck":
                lastClientSequence = message.sequence
                let allowed = synchronized && !paused && !stopped && pendingMoveRequestID == nil
                    && message.payload?.gameID != nil && message.payload?.gameID == currentSnapshot?.gameID
                return try serverMessage(type: "jj.recheck.status",
                    payload: BridgePayload(gameID: message.payload?.gameID, reason: allowed ? "checking" : "busy")).encoded()

            case "session.pause":
                lastClientSequence = message.sequence
                synchronized = false
                paused = true
                pendingSyncHash = nil
                return try serverMessage(
                    type: "session.paused",
                    payload: BridgePayload(reason: message.payload?.reason ?? "client-request")
                ).encoded()

            case "session.stop":
                lastClientSequence = message.sequence
                synchronized = false
                paused = true
                stopped = true
                pendingSyncHash = nil
                pendingMoveRequestID = nil
                return try serverMessage(type: "session.stopped").encoded()

            case "chess.move":
                guard synchronized, !paused, let snapshot = currentSnapshot else {
                    throw BridgeProtocolError.fullSyncRequired
                }
                guard pendingMoveRequestID == nil else { throw BridgeProtocolError.moveAlreadyPending }
                guard let payload = message.payload,
                      let requestID = payload.requestId?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !requestID.isEmpty,
                      payload.gameID == snapshot.gameID,
                      payload.mover == snapshot.sideToMove,
                      payload.beforeHash == snapshot.boardHash,
                      let from = payload.from, validICCS(from),
                      let to = payload.to, validICCS(to),
                      from != to,
                      let expectedAfterHash = payload.expectedAfterHash,
                      !expectedAfterHash.isEmpty,
                      expectedAfterHash != snapshot.boardHash else {
                    throw BridgeProtocolError.invalidPayload("chess.move 字段、对局或摘要无效")
                }
                lastClientSequence = message.sequence
                pendingMoveRequestID = requestID
                return try serverMessage(
                    type: "chess.move.accepted",
                    payload: BridgePayload(
                        gameID: snapshot.gameID,
                        reason: "awaiting-jj-confirmation",
                        requestId: requestID,
                        mover: payload.mover,
                        from: from,
                        to: to,
                        beforeHash: snapshot.boardHash,
                        expectedAfterHash: expectedAfterHash
                    )
                ).encoded()

            default:
                throw BridgeProtocolError.unsupportedMessage(message.type)
            }
        } catch {
            synchronized = false
            paused = true
            pendingSyncHash = nil
            pendingMoveRequestID = nil
            throw error
        }
    }

    public func publishFullSync(snapshot: BridgeSnapshot, mapping: ChessSideMapping) throws -> [Data] {
        guard connected, paired else { throw BridgeProtocolError.notPaired }
        guard !stopped else { throw BridgeProtocolError.unsupportedMessage("session.stopped") }
        try ensureServerSequenceCapacity(2)
        currentSnapshot = snapshot
        pendingSyncHash = snapshot.boardHash
        pendingMoveRequestID = nil
        synchronized = false
        paused = true

        let start = try serverMessage(
            type: "session.start",
            payload: BridgePayload(
                gameID: snapshot.gameID,
                jjUserSide: mapping.jjUserSide,
                chessUserSide: mapping.chessUserSide,
                chessAISide: mapping.chessAISide,
                reason: "full-sync-required"
            )
        ).encoded()
        let board = try serverMessage(
            type: "jj.snapshot",
            payload: BridgePayload(
                gameID: snapshot.gameID,
                board: snapshot.board,
                sideToMove: snapshot.sideToMove,
                phase: snapshot.phase,
                observedAt: snapshot.observedAt,
                boardHash: snapshot.boardHash,
                full: true
            )
        ).encoded()
        return [start, board]
    }

    public func publishSnapshot(_ snapshot: BridgeSnapshot) throws -> Data {
        guard connected, paired else { throw BridgeProtocolError.notPaired }
        guard synchronized, !paused else { throw BridgeProtocolError.fullSyncRequired }
        currentSnapshot = snapshot
        pendingMoveRequestID = nil
        return try serverMessage(
            type: "jj.snapshot",
            payload: BridgePayload(
                gameID: snapshot.gameID,
                board: snapshot.board,
                sideToMove: snapshot.sideToMove,
                phase: snapshot.phase,
                observedAt: snapshot.observedAt,
                boardHash: snapshot.boardHash,
                full: false
            )
        ).encoded()
    }

    public func status() -> (connected: Bool, paired: Bool, synchronized: Bool, paused: Bool, stopped: Bool, boardHash: String?) {
        (connected, paired, synchronized, paused, stopped, currentSnapshot?.boardHash)
    }

    private func handleHello(_ message: BridgeEnvelope, now: Date) throws -> BridgeEnvelope {
        guard connected else { throw BridgeProtocolError.notPaired }
        guard !paired else { throw BridgeProtocolError.invalidClient }
        guard message.sequence == 0, message.sessionID == nil else {
            throw BridgeProtocolError.invalidPayload("hello 必须使用 sequence=0 且不携带 sessionID")
        }
        guard let payload = message.payload else { throw BridgeProtocolError.invalidClient }
        guard payload.role == "chess",
              let clientID = payload.clientID,
              !clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              payload.supportedVersions?.contains(BridgeProtocol.currentVersion) == true else {
            throw BridgeProtocolError.invalidClient
        }
        guard lastClientSequence < UInt64.max else { throw BridgeProtocolError.sequenceExhausted }
        try ensureServerSequenceCapacity(1)

        let isReconnect = pairedClientID != nil
        if let pairedClientID {
            guard pairedClientID == clientID,
                  let expectedToken = reconnectToken,
                  let suppliedToken = payload.reconnectToken,
                  constantTimeEqual(suppliedToken, expectedToken) else {
                throw BridgeProtocolError.invalidClient
            }
        } else {
            guard !pairingConsumed else { throw BridgeProtocolError.invalidPairingToken }
            guard now < pairingExpiresAt else { throw BridgeProtocolError.pairingExpired }
            guard let suppliedToken = payload.pairingToken,
                  constantTimeEqual(suppliedToken, pairingToken) else {
                throw BridgeProtocolError.invalidPairingToken
            }
        }
        let rotatedReconnectToken = Self.makeReconnectToken()
        if !isReconnect {
            pairingConsumed = true
            pairedClientID = clientID
        }
        reconnectToken = rotatedReconnectToken
        paired = true
        synchronized = false
        paused = true
        pendingSyncHash = nil
        return try serverMessage(
            type: "hello",
            payload: BridgePayload(
                reconnectToken: rotatedReconnectToken,
                clientID: clientID,
                selectedVersion: BridgeProtocol.currentVersion,
                reason: "paired-awaiting-full-sync",
                nextClientSequence: lastClientSequence + 1
            )
        )
    }

    private func serverMessage(type: String, payload: BridgePayload? = nil) throws -> BridgeEnvelope {
        try ensureServerSequenceCapacity(1)
        guard let sequence = nextServerSequence else { throw BridgeProtocolError.sequenceExhausted }
        let message = BridgeEnvelope(type: type, sessionID: sessionID, sequence: sequence, payload: payload)
        nextServerSequence = sequence == UInt64.max ? nil : sequence + 1
        return message
    }

    private func ensureServerSequenceCapacity(_ count: UInt64) throws {
        guard count > 0, let nextServerSequence,
              count - 1 <= UInt64.max - nextServerSequence else {
            throw BridgeProtocolError.sequenceExhausted
        }
    }

    private func validICCS(_ value: String) -> Bool {
        guard value.count == 2 else { return false }
        let characters = Array(value)
        return characters[0] >= "a" && characters[0] <= "i"
            && characters[1] >= "0" && characters[1] <= "9"
    }

    private func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.utf8)
        let right = Array(rhs.utf8)
        var difference = UInt64(left.count ^ right.count)
        let count = max(left.count, right.count)
        for index in 0..<count {
            let a = index < left.count ? left[index] : 0
            let b = index < right.count ? right[index] : 0
            difference |= UInt64(a ^ b)
        }
        return difference == 0
    }

    private static func makeReconnectToken() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &generator)) }.joined()
    }
}
