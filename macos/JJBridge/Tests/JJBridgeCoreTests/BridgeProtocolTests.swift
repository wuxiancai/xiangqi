import Foundation
import Testing
@testable import JJBridgeCore

@Test func envelopeRoundTripsWithVersionAndSequence() throws {
    let message = BridgeEnvelope(
        type: "hello",
        sequence: 0,
        payload: BridgePayload(clientID: "chess-web", role: "chess", supportedVersions: [1])
    )
    let decoded = try BridgeEnvelope.decode(message.encoded())
    #expect(decoded == message)
}

@Test func oversizedMessagesAreRejectedBeforeDecoding() {
    let bytes = Data(repeating: 0x20, count: BridgeProtocol.maximumMessageBytes + 1)
    #expect(throws: BridgeProtocolError.messageTooLarge) {
        try BridgeEnvelope.decode(bytes)
    }
}

@Test func snapshotRequiresNinetySquaresAndMatchingPositionKey() throws {
    let board = Array<String?>(repeating: nil, count: 90)
    let hash = board.map { $0 ?? "." }.joined() + ":red"
    let snapshot = try BridgeSnapshot(
        gameID: "game-1",
        board: board,
        sideToMove: "red",
        phase: "playing",
        observedAt: 123,
        boardHash: hash
    )
    #expect(snapshot.boardHash == hash)
    #expect(throws: BridgeProtocolError.invalidSnapshot("棋盘必须包含 90 格")) {
        try BridgeSnapshot(gameID: "game-1", board: [nil], sideToMove: "red", phase: "playing", observedAt: 1, boardHash: "bad")
    }
    #expect(throws: BridgeProtocolError.invalidSnapshot("boardHash 与棋盘或行棋方不一致")) {
        try BridgeSnapshot(gameID: "game-1", board: board, sideToMove: "red", phase: "playing", observedAt: 1, boardHash: "bad")
    }
}

@Test func sideMappingMatchesTheJJBridgeDecision() throws {
    let jjRed = try ChessSideMapping(jjUserSide: "red")
    #expect(jjRed.chessUserSide == "black")
    #expect(jjRed.chessAISide == "red")

    let jjBlack = try ChessSideMapping(jjUserSide: "black")
    #expect(jjBlack.chessUserSide == "red")
    #expect(jjBlack.chessAISide == "black")
    #expect(throws: BridgeProtocolError.invalidPayload("JJ 用户执方必须是 red 或 black")) {
        _ = try ChessSideMapping(jjUserSide: "unknown")
    }
}
