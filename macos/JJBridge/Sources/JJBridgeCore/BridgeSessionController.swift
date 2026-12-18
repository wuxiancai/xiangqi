import Foundation

public actor BridgeSessionController {
    private let coordinator: BridgeSessionCoordinator
    private let mapping: ChessSideMapping
    private var latestSnapshot: BridgeSnapshot?
    private var readyForFullSync = false
    private var fullSyncAwaitingAck = false

    public init(coordinator: BridgeSessionCoordinator, mapping: ChessSideMapping) {
        self.coordinator = coordinator
        self.mapping = mapping
    }

    public func connectionOpened() async throws {
        readyForFullSync = false
        fullSyncAwaitingAck = false
        try await coordinator.connectionOpened()
    }

    public func connectionClosed() async {
        readyForFullSync = false
        fullSyncAwaitingAck = false
        await coordinator.connectionClosed()
    }

    public func pause(reason: String) async throws -> Data {
        readyForFullSync = false
        fullSyncAwaitingAck = false
        return try await coordinator.pause(reason: reason)
    }

    public func handleIncoming(_ data: Data) async throws -> [Data] {
        do {
            let incoming = try BridgeEnvelope.decode(data)
            if incoming.type == "chess.move", incoming.payload?.mover != mapping.chessAISide {
                throw BridgeProtocolError.invalidPayload("chess.move 必须由 Chess AI 方发送")
            }
            let response = try await coordinator.receive(data)
            var messages = [response]

            switch incoming.type {
            case "hello":
                readyForFullSync = true
                fullSyncAwaitingAck = false
                if let latestSnapshot {
                    messages.append(contentsOf: try await coordinator.publishFullSync(
                        snapshot: latestSnapshot,
                        mapping: mapping
                    ))
                    fullSyncAwaitingAck = true
                    readyForFullSync = false
                }

            case "sync.ack":
                fullSyncAwaitingAck = false
                let status = await coordinator.status()
                if let latestSnapshot, status.boardHash != latestSnapshot.boardHash {
                    messages.append(try await coordinator.publishSnapshot(latestSnapshot))
                }

            case "session.pause", "session.stop":
                readyForFullSync = false
                fullSyncAwaitingAck = false

            default:
                break
            }
            return messages
        } catch {
            readyForFullSync = false
            fullSyncAwaitingAck = false
            throw error
        }
    }

    public func acceptSnapshot(_ snapshot: BridgeSnapshot) async throws -> [Data] {
        if let latestSnapshot, snapshot.observedAt < latestSnapshot.observedAt {
            throw BridgeProtocolError.invalidPayload("快照时间戳早于当前快照")
        }
        latestSnapshot = snapshot

        if readyForFullSync, !fullSyncAwaitingAck {
            let messages = try await coordinator.publishFullSync(snapshot: snapshot, mapping: mapping)
            fullSyncAwaitingAck = true
            readyForFullSync = false
            return messages
        }

        let status = await coordinator.status()
        guard status.connected, status.paired, status.synchronized, !status.paused, !status.stopped else {
            return []
        }
        return [try await coordinator.publishSnapshot(snapshot)]
    }
}
