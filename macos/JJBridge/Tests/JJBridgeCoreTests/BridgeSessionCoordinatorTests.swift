import Foundation
import Testing
@testable import JJBridgeCore

private let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)

private func initialBoard() -> [String?] {
    var board = Array<String?>(repeating: nil, count: 90)
    board[4] = "k"
    board[85] = "K"
    return board
}

private func makeSnapshot() throws -> BridgeSnapshot {
    let board = initialBoard()
    let hash = board.map { $0 ?? "." }.joined() + ":red"
    return try BridgeSnapshot(gameID: "jj-game-1", board: board, sideToMove: "red", phase: "playing", observedAt: 42, boardHash: hash)
}

private func hello(token: String, clientID: String = "chess-web") throws -> Data {
    try BridgeEnvelope(
        type: "hello",
        sequence: 0,
        payload: BridgePayload(pairingToken: token, clientID: clientID, role: "chess", supportedVersions: [1])
    ).encoded()
}

private func reconnectHello(token: String, clientID: String = "chess-web") throws -> Data {
    try BridgeEnvelope(
        type: "hello",
        sequence: 0,
        payload: BridgePayload(reconnectToken: token, clientID: clientID, role: "chess", supportedVersions: [1])
    ).encoded()
}

@Test func pairingRequiresValidTokenClientAndUnexpiredGrant() async throws {
    let coordinator = BridgeSessionCoordinator(pairingToken: "secret-token", pairingExpiresAt: fixedDate.addingTimeInterval(60))
    try await coordinator.connectionOpened()
    let response = try await coordinator.receive(hello(token: "secret-token"), now: fixedDate)
    let decoded = try BridgeEnvelope.decode(response)
    let sessionID = await coordinator.sessionID
    #expect(decoded.type == "hello")
    #expect(decoded.payload?.selectedVersion == 1)
    #expect(decoded.sessionID == sessionID)
    #expect(decoded.payload?.reconnectToken?.count == 64)
    #expect(decoded.payload?.nextClientSequence == 1)

    let expired = BridgeSessionCoordinator(pairingToken: "secret-token", pairingExpiresAt: fixedDate)
    try await expired.connectionOpened()
    await #expect(throws: BridgeProtocolError.pairingExpired) {
        try await expired.receive(hello(token: "secret-token"), now: fixedDate)
    }

    let wrongToken = BridgeSessionCoordinator(pairingToken: "secret-token", pairingExpiresAt: fixedDate.addingTimeInterval(60))
    try await wrongToken.connectionOpened()
    await #expect(throws: BridgeProtocolError.invalidPairingToken) {
        try await wrongToken.receive(hello(token: "wrong"), now: fixedDate)
    }
}

@Test func fullSyncMustBeAcknowledgedBeforeSessionIsReady() async throws {
    let coordinator = BridgeSessionCoordinator(pairingToken: "token", pairingExpiresAt: fixedDate.addingTimeInterval(60))
    try await coordinator.connectionOpened()
    _ = try await coordinator.receive(hello(token: "token"), now: fixedDate)

    let snapshot = try makeSnapshot()
    let messages = try await coordinator.publishFullSync(snapshot: snapshot, mapping: ChessSideMapping(jjUserSide: "red"))
    #expect(messages.count == 2)
    #expect(try BridgeEnvelope.decode(messages[0]).type == "session.start")
    let boardMessage = try BridgeEnvelope.decode(messages[1])
    #expect(boardMessage.type == "jj.snapshot")
    #expect(boardMessage.payload?.full == true)
    #expect(boardMessage.payload?.boardHash == snapshot.boardHash)

    let blockedSnapshot = try makeSnapshot()
    await #expect(throws: BridgeProtocolError.fullSyncRequired) {
        try await coordinator.publishSnapshot(blockedSnapshot)
    }

    let acknowledgement = try BridgeEnvelope(
        type: "sync.ack",
        sessionID: await coordinator.sessionID,
        sequence: 1,
        payload: BridgePayload(boardHash: snapshot.boardHash)
    ).encoded()
    let ready = try BridgeEnvelope.decode(try await coordinator.receive(acknowledgement))
    #expect(ready.type == "session.ready")
    #expect((await coordinator.status()).synchronized)
}

@Test func pausingAfterVisualFaultKeepsTransportConnectedAndRequiresResync() async throws {
    let coordinator = BridgeSessionCoordinator(pairingToken: "token", pairingExpiresAt: fixedDate.addingTimeInterval(60))
    try await coordinator.connectionOpened()
    _ = try await coordinator.receive(hello(token: "token"), now: fixedDate)
    let snapshot = try makeSnapshot()
    _ = try await coordinator.publishFullSync(snapshot: snapshot, mapping: ChessSideMapping(jjUserSide: "red"))
    let acknowledgement = try BridgeEnvelope(
        type: "sync.ack",
        sessionID: await coordinator.sessionID,
        sequence: 1,
        payload: BridgePayload(boardHash: snapshot.boardHash)
    ).encoded()
    _ = try await coordinator.receive(acknowledgement)
    #expect((await coordinator.status()).connected)
    #expect((await coordinator.status()).synchronized)

    let paused = try BridgeEnvelope.decode(try await coordinator.pause(reason: "visual-move-failed"))
    #expect(paused.type == "session.paused")
    #expect(paused.payload?.reason == "visual-move-failed")
    #expect((await coordinator.status()).connected)
    #expect((await coordinator.status()).paused)
    #expect(!(await coordinator.status()).synchronized)
}

@Test func repeatedSequencesAndWrongHashesAreRejected() async throws {
    let coordinator = BridgeSessionCoordinator(pairingToken: "token", pairingExpiresAt: fixedDate.addingTimeInterval(60))
    try await coordinator.connectionOpened()
    _ = try await coordinator.receive(hello(token: "token"), now: fixedDate)
    let snapshot = try makeSnapshot()
    _ = try await coordinator.publishFullSync(snapshot: snapshot, mapping: ChessSideMapping(jjUserSide: "black"))

    let wrongAck = try BridgeEnvelope(
        type: "sync.ack",
        sessionID: await coordinator.sessionID,
        sequence: 1,
        payload: BridgePayload(boardHash: "wrong")
    ).encoded()
    await #expect(throws: BridgeProtocolError.fullSyncRequired) {
        try await coordinator.receive(wrongAck)
    }
    #expect((await coordinator.status()).paused)
    _ = try await coordinator.publishFullSync(snapshot: snapshot, mapping: ChessSideMapping(jjUserSide: "black"))

    let validAck = try BridgeEnvelope(
        type: "sync.ack",
        sessionID: await coordinator.sessionID,
        sequence: 1,
        payload: BridgePayload(boardHash: snapshot.boardHash)
    ).encoded()
    _ = try await coordinator.receive(validAck)
    await #expect(throws: BridgeProtocolError.staleSequence) {
        try await coordinator.receive(validAck)
    }
    #expect((await coordinator.status()).paused)
}

@Test func disconnectPausesAndReconnectRequiresAnotherFullSync() async throws {
    let coordinator = BridgeSessionCoordinator(pairingToken: "token", pairingExpiresAt: fixedDate.addingTimeInterval(60))
    try await coordinator.connectionOpened()
    let initialHello = try BridgeEnvelope.decode(try await coordinator.receive(hello(token: "token"), now: fixedDate))
    let reconnectToken = try #require(initialHello.payload?.reconnectToken)
    let snapshot = try makeSnapshot()
    _ = try await coordinator.publishFullSync(snapshot: snapshot, mapping: ChessSideMapping(jjUserSide: "red"))
    let ack = try BridgeEnvelope(type: "sync.ack", sessionID: await coordinator.sessionID, sequence: 1, payload: BridgePayload(boardHash: snapshot.boardHash)).encoded()
    _ = try await coordinator.receive(ack)
    #expect((await coordinator.status()).synchronized)

    await coordinator.connectionClosed()
    #expect((await coordinator.status()).paused)
    try await coordinator.connectionOpened()
    let reconnect = try reconnectHello(token: reconnectToken)
    let reconnectHello = try BridgeEnvelope.decode(try await coordinator.receive(reconnect, now: fixedDate.addingTimeInterval(600)))
    #expect(reconnectHello.payload?.nextClientSequence == 2)
    await #expect(throws: BridgeProtocolError.fullSyncRequired) {
        try await coordinator.publishSnapshot(snapshot)
    }

    let fullSync = try await coordinator.publishFullSync(snapshot: snapshot, mapping: ChessSideMapping(jjUserSide: "red"))
    #expect(try BridgeEnvelope.decode(fullSync[1]).payload?.full == true)
    let secondAck = try BridgeEnvelope(type: "sync.ack", sessionID: await coordinator.sessionID, sequence: 2, payload: BridgePayload(boardHash: snapshot.boardHash)).encoded()
    _ = try await coordinator.receive(secondAck)
    #expect((await coordinator.status()).synchronized)
}

@Test func reconnectRotatesOneTimeTokenAndPreservesContiguousClientSequence() async throws {
    let coordinator = BridgeSessionCoordinator(pairingToken: "token", pairingExpiresAt: fixedDate.addingTimeInterval(60))
    try await coordinator.connectionOpened()
    let firstHello = try BridgeEnvelope.decode(try await coordinator.receive(hello(token: "token"), now: fixedDate))
    let firstReconnectToken = try #require(firstHello.payload?.reconnectToken)

    let snapshot = try makeSnapshot()
    _ = try await coordinator.publishFullSync(snapshot: snapshot, mapping: ChessSideMapping(jjUserSide: "red"))
    let firstAck = try BridgeEnvelope(
        type: "sync.ack",
        sessionID: await coordinator.sessionID,
        sequence: 1,
        payload: BridgePayload(boardHash: snapshot.boardHash)
    ).encoded()
    _ = try await coordinator.receive(firstAck)
    await coordinator.connectionClosed()

    try await coordinator.connectionOpened()
    let secondHello = try BridgeEnvelope.decode(try await coordinator.receive(reconnectHello(token: firstReconnectToken)))
    let secondReconnectToken = try #require(secondHello.payload?.reconnectToken)
    #expect(secondReconnectToken != firstReconnectToken)
    #expect(secondHello.payload?.nextClientSequence == 2)
    await coordinator.connectionClosed()

    try await coordinator.connectionOpened()
    await #expect(throws: BridgeProtocolError.invalidClient) {
        try await coordinator.receive(reconnectHello(token: firstReconnectToken))
    }
    await coordinator.connectionClosed()

    try await coordinator.connectionOpened()
    let thirdHello = try BridgeEnvelope.decode(try await coordinator.receive(reconnectHello(token: secondReconnectToken)))
    #expect(thirdHello.payload?.nextClientSequence == 2)
    let nextReconnectToken = try #require(thirdHello.payload?.reconnectToken)
    #expect(nextReconnectToken != secondReconnectToken)

    _ = try await coordinator.publishFullSync(snapshot: snapshot, mapping: ChessSideMapping(jjUserSide: "red"))
    let secondAck = try BridgeEnvelope(
        type: "sync.ack",
        sessionID: await coordinator.sessionID,
        sequence: 2,
        payload: BridgePayload(boardHash: snapshot.boardHash)
    ).encoded()
    _ = try await coordinator.receive(secondAck)
    #expect((await coordinator.status()).synchronized)
}

@Test func skippedClientSequenceIsRejectedAndPausesTheSession() async throws {
    let coordinator = BridgeSessionCoordinator(pairingToken: "token", pairingExpiresAt: fixedDate.addingTimeInterval(60))
    try await coordinator.connectionOpened()
    _ = try await coordinator.receive(hello(token: "token"), now: fixedDate)
    let snapshot = try makeSnapshot()
    _ = try await coordinator.publishFullSync(snapshot: snapshot, mapping: ChessSideMapping(jjUserSide: "red"))
    let ack = try BridgeEnvelope(
        type: "sync.ack",
        sessionID: await coordinator.sessionID,
        sequence: 1,
        payload: BridgePayload(boardHash: snapshot.boardHash)
    ).encoded()
    _ = try await coordinator.receive(ack)

    let skippedPause = try BridgeEnvelope(
        type: "session.pause",
        sessionID: await coordinator.sessionID,
        sequence: 3,
        payload: BridgePayload(reason: "test")
    ).encoded()
    await #expect(throws: BridgeProtocolError.staleSequence) {
        try await coordinator.receive(skippedPause)
    }
    #expect((await coordinator.status()).paused)
    #expect(!(await coordinator.status()).synchronized)
}

@Test func clientSequenceExhaustionRequiresANewSessionWithoutWrapping() async throws {
    let coordinator = BridgeSessionCoordinator(
        pairingToken: "token",
        pairingExpiresAt: fixedDate.addingTimeInterval(60),
        initialClientSequence: UInt64.max - 1,
        initialServerSequence: 1
    )
    try await coordinator.connectionOpened()
    let firstHello = try BridgeEnvelope.decode(try await coordinator.receive(hello(token: "token"), now: fixedDate))
    let reconnectToken = try #require(firstHello.payload?.reconnectToken)
    #expect(firstHello.payload?.nextClientSequence == UInt64.max)

    let snapshot = try makeSnapshot()
    _ = try await coordinator.publishFullSync(snapshot: snapshot, mapping: ChessSideMapping(jjUserSide: "red"))
    let finalAck = try BridgeEnvelope(
        type: "sync.ack",
        sessionID: await coordinator.sessionID,
        sequence: UInt64.max,
        payload: BridgePayload(boardHash: snapshot.boardHash)
    ).encoded()
    _ = try await coordinator.receive(finalAck)
    await coordinator.connectionClosed()

    try await coordinator.connectionOpened()
    await #expect(throws: BridgeProtocolError.sequenceExhausted) {
        try await coordinator.receive(reconnectHello(token: reconnectToken))
    }
}

@Test func serverSequenceExhaustionRejectsAnIncompleteFullSyncAtomically() async throws {
    let coordinator = BridgeSessionCoordinator(
        pairingToken: "token",
        pairingExpiresAt: fixedDate.addingTimeInterval(60),
        initialClientSequence: 0,
        initialServerSequence: UInt64.max - 1
    )
    try await coordinator.connectionOpened()
    let firstHello = try BridgeEnvelope.decode(try await coordinator.receive(hello(token: "token"), now: fixedDate))
    #expect(firstHello.sequence == UInt64.max - 1)

    let snapshot = try makeSnapshot()
    await #expect(throws: BridgeProtocolError.sequenceExhausted) {
        try await coordinator.publishFullSync(snapshot: snapshot, mapping: ChessSideMapping(jjUserSide: "red"))
    }
    #expect((await coordinator.status()).boardHash == nil)
    #expect((await coordinator.status()).paused)
}

@Test func unsupportedClientMessageImmediatelyPausesSynchronization() async throws {
    let coordinator = BridgeSessionCoordinator(pairingToken: "token", pairingExpiresAt: fixedDate.addingTimeInterval(60))
    try await coordinator.connectionOpened()
    _ = try await coordinator.receive(hello(token: "token"), now: fixedDate)
    let snapshot = try makeSnapshot()
    _ = try await coordinator.publishFullSync(snapshot: snapshot, mapping: ChessSideMapping(jjUserSide: "red"))
    let ack = try BridgeEnvelope(
        type: "sync.ack",
        sessionID: await coordinator.sessionID,
        sequence: 1,
        payload: BridgePayload(boardHash: snapshot.boardHash)
    ).encoded()
    _ = try await coordinator.receive(ack)

    let unsupported = try BridgeEnvelope(
        type: "unexpected.command",
        sessionID: await coordinator.sessionID,
        sequence: 2
    ).encoded()
    await #expect(throws: BridgeProtocolError.unsupportedMessage("unexpected.command")) {
        try await coordinator.receive(unsupported)
    }
    #expect((await coordinator.status()).paused)
    #expect(!(await coordinator.status()).synchronized)
}

@Test func pairingTokenIsConsumedAndReconnectIsBoundToTheOriginalClient() async throws {
    let coordinator = BridgeSessionCoordinator(pairingToken: "one-time-token", pairingExpiresAt: fixedDate.addingTimeInterval(60))
    try await coordinator.connectionOpened()
    let first = try BridgeEnvelope.decode(try await coordinator.receive(hello(token: "one-time-token"), now: fixedDate))
    let reconnectToken = try #require(first.payload?.reconnectToken)
    await coordinator.connectionClosed()

    try await coordinator.connectionOpened()
    await #expect(throws: BridgeProtocolError.invalidClient) {
        let message = try BridgeEnvelope(
            type: "hello", sequence: 0,
            payload: BridgePayload(pairingToken: "one-time-token", clientID: "other-client", role: "chess", supportedVersions: [1])
        ).encoded()
        _ = try await coordinator.receive(message, now: fixedDate)
    }
    await coordinator.connectionClosed()

    try await coordinator.connectionOpened()
    await #expect(throws: BridgeProtocolError.invalidClient) {
        let message = try BridgeEnvelope(
            type: "hello", sequence: 0,
            payload: BridgePayload(reconnectToken: reconnectToken, clientID: "other-client", role: "chess", supportedVersions: [1])
        ).encoded()
        _ = try await coordinator.receive(message, now: fixedDate)
    }
}

@Test func clientPauseImmediatelyDisablesSnapshotPublishing() async throws {
    let coordinator = BridgeSessionCoordinator(pairingToken: "token", pairingExpiresAt: fixedDate.addingTimeInterval(60))
    try await coordinator.connectionOpened()
    _ = try await coordinator.receive(hello(token: "token"), now: fixedDate)
    let snapshot = try makeSnapshot()
    _ = try await coordinator.publishFullSync(snapshot: snapshot, mapping: ChessSideMapping(jjUserSide: "red"))
    let ack = try BridgeEnvelope(type: "sync.ack", sessionID: await coordinator.sessionID, sequence: 1, payload: BridgePayload(boardHash: snapshot.boardHash)).encoded()
    _ = try await coordinator.receive(ack)

    let pause = try BridgeEnvelope(type: "session.pause", sessionID: await coordinator.sessionID, sequence: 2, payload: BridgePayload(reason: "user-request")).encoded()
    let response = try BridgeEnvelope.decode(try await coordinator.receive(pause))
    #expect(response.type == "session.paused")
    #expect((await coordinator.status()).paused)
    await #expect(throws: BridgeProtocolError.fullSyncRequired) {
        try await coordinator.publishSnapshot(snapshot)
    }
}
