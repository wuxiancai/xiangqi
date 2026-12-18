import Foundation
import Testing
@testable import JJBridgeCore

private let controllerFixedDate = Date(timeIntervalSince1970: 1_800_000_000)

private func controllerSnapshot(observedAt: UInt64 = 42, sideToMove: String = "red") throws -> BridgeSnapshot {
    var board = Array<String?>(repeating: nil, count: 90)
    board[4] = "k"
    board[85] = "K"
    let hash = board.map { $0 ?? "." }.joined() + ":" + sideToMove
    return try BridgeSnapshot(
        gameID: "controller-game",
        board: board,
        sideToMove: sideToMove,
        phase: "playing",
        observedAt: observedAt,
        boardHash: hash
    )
}

private func controllerHello(token: String) throws -> Data {
    try BridgeEnvelope(
        type: "hello",
        sequence: 0,
        payload: BridgePayload(pairingToken: token, clientID: "controller-client", role: "chess", supportedVersions: [1])
    ).encoded()
}

@Test func controllerStagesSnapshotBeforePairingAndPublishesItAfterHello() async throws {
    let coordinator = BridgeSessionCoordinator(
        pairingToken: "controller-token",
        pairingExpiresAt: controllerFixedDate.addingTimeInterval(60)
    )
    let controller = BridgeSessionController(
        coordinator: coordinator,
        mapping: try ChessSideMapping(jjUserSide: "black")
    )
    let snapshot = try controllerSnapshot()

    #expect(try await controller.acceptSnapshot(snapshot).isEmpty)
    try await controller.connectionOpened()
    let messages = try await controller.handleIncoming(controllerHello(token: "controller-token"))
    #expect(messages.count == 3)

    let hello = try BridgeEnvelope.decode(messages[0])
    let start = try BridgeEnvelope.decode(messages[1])
    let fullSnapshot = try BridgeEnvelope.decode(messages[2])
    #expect(hello.type == "hello")
    #expect(start.type == "session.start")
    #expect(start.payload?.jjUserSide == "black")
    #expect(start.payload?.chessUserSide == "red")
    #expect(fullSnapshot.payload?.full == true)
    #expect(fullSnapshot.payload?.boardHash == snapshot.boardHash)

    let acknowledgement = try BridgeEnvelope(
        type: "sync.ack",
        sessionID: hello.sessionID,
        sequence: 1,
        payload: BridgePayload(boardHash: snapshot.boardHash)
    ).encoded()
    let ready = try await controller.handleIncoming(acknowledgement)
    #expect(try BridgeEnvelope.decode(ready[0]).type == "session.ready")

    let update = try await controller.acceptSnapshot(controllerSnapshot(observedAt: 43, sideToMove: "black"))
    let updateMessage = try BridgeEnvelope.decode(try #require(update.first))
    #expect(updateMessage.type == "jj.snapshot")
    #expect(updateMessage.payload?.full == false)
    #expect(updateMessage.payload?.sideToMove == "black")
}

@Test func controllerRejectsStaleSnapshotsAndKeepsTheLastValidOne() async throws {
    let coordinator = BridgeSessionCoordinator(
        pairingToken: "controller-token",
        pairingExpiresAt: controllerFixedDate.addingTimeInterval(60)
    )
    let controller = BridgeSessionController(
        coordinator: coordinator,
        mapping: try ChessSideMapping(jjUserSide: "red")
    )
    let current = try controllerSnapshot(observedAt: 42)
    _ = try await controller.acceptSnapshot(current)

    await #expect(throws: BridgeProtocolError.invalidPayload("快照时间戳早于当前快照")) {
        _ = try await controller.acceptSnapshot(controllerSnapshot(observedAt: 41, sideToMove: "black"))
    }

    try await controller.connectionOpened()
    let messages = try await controller.handleIncoming(controllerHello(token: "controller-token"))
    let fullSnapshot = try BridgeEnvelope.decode(try #require(messages.last))
    #expect(fullSnapshot.payload?.boardHash == current.boardHash)
}

@Test func controllerAcceptsOneAIMoveAndRejectsAnOverlappingRequest() async throws {
    let coordinator = BridgeSessionCoordinator(
        pairingToken: "controller-token",
        pairingExpiresAt: controllerFixedDate.addingTimeInterval(60)
    )
    let controller = BridgeSessionController(
        coordinator: coordinator,
        mapping: try ChessSideMapping(jjUserSide: "black")
    )
    let snapshot = try controllerSnapshot(sideToMove: "black")
    _ = try await controller.acceptSnapshot(snapshot)
    try await controller.connectionOpened()
    let helloMessages = try await controller.handleIncoming(controllerHello(token: "controller-token"))
    let hello = try BridgeEnvelope.decode(helloMessages[0])
    let acknowledgement = try BridgeEnvelope(
        type: "sync.ack",
        sessionID: hello.sessionID,
        sequence: 1,
        payload: BridgePayload(boardHash: snapshot.boardHash)
    ).encoded()
    _ = try await controller.handleIncoming(acknowledgement)

    let movePayload = BridgePayload(
        gameID: snapshot.gameID,
        requestId: "request-1",
        mover: "black",
        from: "e7",
        to: "e6",
        beforeHash: snapshot.boardHash,
        expectedAfterHash: "expected-after-hash"
    )
    let move = try BridgeEnvelope(
        type: "chess.move",
        sessionID: hello.sessionID,
        sequence: 2,
        payload: movePayload
    ).encoded()
    let accepted = try await controller.handleIncoming(move)
    let acceptedMessage = try BridgeEnvelope.decode(try #require(accepted.first))
    #expect(acceptedMessage.type == "chess.move.accepted")
    #expect(acceptedMessage.payload?.requestId == "request-1")

    let overlapping = try BridgeEnvelope(
        type: "chess.move",
        sessionID: hello.sessionID,
        sequence: 3,
        payload: movePayload
    ).encoded()
    await #expect(throws: BridgeProtocolError.moveAlreadyPending) {
        _ = try await controller.handleIncoming(overlapping)
    }
}
