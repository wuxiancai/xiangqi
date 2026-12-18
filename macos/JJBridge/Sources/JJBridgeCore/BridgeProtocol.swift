import Foundation

public enum BridgeProtocol {
    public static let currentVersion = 1
    public static let maximumMessageBytes = 64 * 1024
}

public enum BridgeProtocolError: Error, Equatable, LocalizedError {
    case messageTooLarge
    case malformedMessage
    case unsupportedVersion(Int)
    case invalidPairingToken
    case pairingExpired
    case invalidClient
    case notPaired
    case sessionMismatch
    case staleSequence
    case sequenceExhausted
    case fullSyncRequired
    case invalidSnapshot(String)
    case invalidPayload(String)
    case unsupportedMessage(String)
    case moveAlreadyPending

    public var errorDescription: String? {
        switch self {
        case .messageTooLarge: "WebSocket 消息超过 64 KiB 限制"
        case .malformedMessage: "WebSocket 消息不是有效的协议 JSON"
        case .unsupportedVersion(let version): "不支持协议版本 \(version)"
        case .invalidPairingToken: "配对令牌无效"
        case .pairingExpired: "配对令牌已过期"
        case .invalidClient: "客户端身份无效"
        case .notPaired: "客户端尚未完成配对"
        case .sessionMismatch: "消息不属于当前联动会话"
        case .staleSequence: "消息序号重复或没有递增"
        case .sequenceExhausted: "消息序号已耗尽，必须重新建立会话"
        case .fullSyncRequired: "当前会话必须先完成全量棋盘同步"
        case .invalidSnapshot(let reason): "棋盘快照无效：\(reason)"
        case .invalidPayload(let reason): "协议消息字段无效：\(reason)"
        case .unsupportedMessage(let type): "当前阶段不支持消息类型：\(type)"
        case .moveAlreadyPending: "上一着尚未完成同步确认"
        }
    }
}

public struct BridgePayload: Codable, Equatable, Sendable {
    public var pairingToken: String?
    public var reconnectToken: String?
    public var clientID: String?
    public var role: String?
    public var supportedVersions: [Int]?
    public var selectedVersion: Int?
    public var gameID: String?
    public var board: [String?]?
    public var sideToMove: String?
    public var phase: String?
    public var observedAt: UInt64?
    public var boardHash: String?
    public var full: Bool?
    public var jjUserSide: String?
    public var chessUserSide: String?
    public var chessAISide: String?
    public var reason: String?
    public var nextClientSequence: UInt64?
    public var requestId: String?
    public var mover: String?
    public var from: String?
    public var to: String?
    public var beforeHash: String?
    public var expectedAfterHash: String?

    public init(
        pairingToken: String? = nil,
        reconnectToken: String? = nil,
        clientID: String? = nil,
        role: String? = nil,
        supportedVersions: [Int]? = nil,
        selectedVersion: Int? = nil,
        gameID: String? = nil,
        board: [String?]? = nil,
        sideToMove: String? = nil,
        phase: String? = nil,
        observedAt: UInt64? = nil,
        boardHash: String? = nil,
        full: Bool? = nil,
        jjUserSide: String? = nil,
        chessUserSide: String? = nil,
        chessAISide: String? = nil,
        reason: String? = nil,
        nextClientSequence: UInt64? = nil,
        requestId: String? = nil,
        mover: String? = nil,
        from: String? = nil,
        to: String? = nil,
        beforeHash: String? = nil,
        expectedAfterHash: String? = nil
    ) {
        self.pairingToken = pairingToken
        self.reconnectToken = reconnectToken
        self.clientID = clientID
        self.role = role
        self.supportedVersions = supportedVersions
        self.selectedVersion = selectedVersion
        self.gameID = gameID
        self.board = board
        self.sideToMove = sideToMove
        self.phase = phase
        self.observedAt = observedAt
        self.boardHash = boardHash
        self.full = full
        self.jjUserSide = jjUserSide
        self.chessUserSide = chessUserSide
        self.chessAISide = chessAISide
        self.reason = reason
        self.nextClientSequence = nextClientSequence
        self.requestId = requestId
        self.mover = mover
        self.from = from
        self.to = to
        self.beforeHash = beforeHash
        self.expectedAfterHash = expectedAfterHash
    }
}

public struct BridgeEnvelope: Codable, Equatable, Sendable {
    public let protocolVersion: Int
    public let type: String
    public let sessionID: String?
    public let sequence: UInt64
    public let payload: BridgePayload?

    public init(
        protocolVersion: Int = BridgeProtocol.currentVersion,
        type: String,
        sessionID: String? = nil,
        sequence: UInt64,
        payload: BridgePayload? = nil
    ) {
        self.protocolVersion = protocolVersion
        self.type = type
        self.sessionID = sessionID
        self.sequence = sequence
        self.payload = payload
    }

    public func encoded() throws -> Data {
        let data = try JSONEncoder().encode(self)
        guard data.count <= BridgeProtocol.maximumMessageBytes else {
            throw BridgeProtocolError.messageTooLarge
        }
        return data
    }

    public static func decode(_ data: Data) throws -> BridgeEnvelope {
        guard data.count <= BridgeProtocol.maximumMessageBytes else {
            throw BridgeProtocolError.messageTooLarge
        }
        do {
            return try JSONDecoder().decode(BridgeEnvelope.self, from: data)
        } catch {
            throw BridgeProtocolError.malformedMessage
        }
    }
}

public struct BridgeSnapshot: Codable, Equatable, Sendable {
    public let gameID: String
    public let board: [String?]
    public let sideToMove: String
    public let phase: String
    public let observedAt: UInt64
    public let boardHash: String

    public init(
        gameID: String,
        board: [String?],
        sideToMove: String,
        phase: String,
        observedAt: UInt64,
        boardHash: String
    ) throws {
        guard !gameID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BridgeProtocolError.invalidSnapshot("gameID 不能为空")
        }
        guard board.count == 90 else {
            throw BridgeProtocolError.invalidSnapshot("棋盘必须包含 90 格")
        }
        let allowedPieces = Set("rheakcpRHEAKCP".map(String.init))
        guard board.allSatisfy({ $0 == nil || allowedPieces.contains($0!) }) else {
            throw BridgeProtocolError.invalidSnapshot("棋子编码无效")
        }
        guard sideToMove == "red" || sideToMove == "black" else {
            throw BridgeProtocolError.invalidSnapshot("sideToMove 必须是 red 或 black")
        }
        guard ["waiting", "playing", "finished", "unknown"].contains(phase) else {
            throw BridgeProtocolError.invalidSnapshot("phase 无效")
        }
        let expectedHash = board.map { $0 ?? "." }.joined() + ":" + sideToMove
        guard boardHash == expectedHash else {
            throw BridgeProtocolError.invalidSnapshot("boardHash 与棋盘或行棋方不一致")
        }
        self.gameID = gameID
        self.board = board
        self.sideToMove = sideToMove
        self.phase = phase
        self.observedAt = observedAt
        self.boardHash = boardHash
    }

    public var payload: BridgePayload {
        BridgePayload(
            gameID: gameID,
            board: board,
            sideToMove: sideToMove,
            phase: phase,
            observedAt: observedAt,
            boardHash: boardHash
        )
    }
}

public struct ChessSideMapping: Equatable, Sendable {
    public let jjUserSide: String
    public let chessUserSide: String
    public let chessAISide: String

    public init(jjUserSide: String) throws {
        guard jjUserSide == "red" || jjUserSide == "black" else {
            throw BridgeProtocolError.invalidPayload("JJ 用户执方必须是 red 或 black")
        }
        self.jjUserSide = jjUserSide
        self.chessUserSide = jjUserSide == "red" ? "black" : "red"
        self.chessAISide = jjUserSide
    }
}
