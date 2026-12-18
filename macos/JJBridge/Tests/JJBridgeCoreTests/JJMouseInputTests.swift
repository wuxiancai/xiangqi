import CoreGraphics
import Foundation
import Testing
@testable import JJBridgeCore

private final class RecordingMousePoster: JJMouseEventPosting, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var clicks: [(point: CGPoint, target: JJMouseInputTarget)] = []

    var points: [CGPoint] { clicks.map(\.point) }

    func click(at point: CGPoint, target: JJMouseInputTarget) throws {
        lock.lock()
        clicks.append((point, target))
        lock.unlock()
    }
}

private final class BlockingDestinationMousePoster: JJMouseEventPosting, @unchecked Sendable {
    private let condition = NSCondition()
    private var storage: [CGPoint] = []
    private var destinationBlocked = false
    private var destinationReleased = false

    var points: [CGPoint] {
        condition.lock()
        defer { condition.unlock() }
        return storage
    }

    func click(at point: CGPoint, target: JJMouseInputTarget) throws {
        condition.lock()
        storage.append(point)
        if storage.count == 2 {
            destinationBlocked = true
            condition.broadcast()
            while !destinationReleased {
                condition.wait()
            }
        }
        condition.unlock()
    }

    func waitForDestination(timeoutNanoseconds: UInt64 = 2_000_000_000) async -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
        while DispatchTime.now().uptimeNanoseconds < deadline {
            let reached = condition.withLock { destinationBlocked }
            if reached { return true }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return false
    }

    func releaseDestination() {
        condition.lock()
        destinationReleased = true
        condition.broadcast()
        condition.unlock()
    }
}

private final class RecordingMouseClickSender: JJMouseClickSending, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [(appID: String, x: Int, y: Int)] = []

    var clicks: [(appID: String, x: Int, y: Int)] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func click(appID: String, x: Int, y: Int) throws {
        lock.lock()
        storage.append((appID, x, y))
        lock.unlock()
    }
}

private let backgroundMouseTarget = JJMouseInputTarget(
    processID: 4242,
    windowID: 77,
    applicationID: "com.tencent.xinWeChat",
    windowFrame: CGRect(x: 4457, y: 164, width: 538, height: 1001)
)

private func mouseBoardSnapshot(sideToMove: String, observedAt: UInt64) throws -> BridgeSnapshot {
    var board = Array<String?>(repeating: nil, count: 90)
    board[4] = "k"
    board[85] = "K"
    let hash = board.map { $0 ?? "." }.joined() + ":" + sideToMove
    return try BridgeSnapshot(
        gameID: "mouse-game",
        board: board,
        sideToMove: sideToMove,
        phase: "playing",
        observedAt: observedAt,
        boardHash: hash
    )
}

private func mouseCommand(before: BridgeSnapshot, after: BridgeSnapshot) -> JJMoveCommand {
    JJMoveCommand(
        type: "jj.move",
        requestId: "mouse-request-1",
        gameID: "mouse-game",
        mover: before.sideToMove,
        from: "e9",
        to: "e8",
        beforeHash: before.boardHash,
        expectedAfterHash: after.boardHash
    )
}

private func waitForClicks(_ poster: RecordingMousePoster, count: Int = 2) async throws {
    for _ in 0..<100 {
        if poster.points.count >= count { return }
        try await Task.sleep(nanoseconds: 1_000_000)
    }
    throw JJMouseInputError.confirmationFailed
}

@Test func boardCalibrationMapsInternalCoordinatesAndOrientation() throws {
    let bounds = CGRect(x: 100, y: 200, width: 800, height: 900)
    let standard = try JJBoardCalibration(intersectionBounds: bounds)
    #expect(try standard.point(forICCS: "a0") == CGPoint(x: 100, y: 200))
    #expect(try standard.point(forICCS: "i9") == CGPoint(x: 900, y: 1100))
    #expect(try standard.point(forICCS: "e5") == CGPoint(x: 500, y: 700))

    let redAtTop = try JJBoardCalibration(intersectionBounds: bounds, orientation: .redAtTop)
    #expect(try redAtTop.point(forICCS: "e0") == CGPoint(x: 500, y: 1100))
    #expect(try redAtTop.point(forICCS: "e9") == CGPoint(x: 500, y: 200))

    let rotated = try JJBoardCalibration(intersectionBounds: bounds, orientation: .rotated180)
    #expect(try rotated.point(forICCS: "a0") == CGPoint(x: 900, y: 1100))
    #expect(try rotated.point(square: 85) == CGPoint(x: 500, y: 200))
}

@Test func boardCalibrationRejectsInvalidBoundsAndCoordinates() throws {
    #expect(throws: JJMouseInputError.invalidCalibration) {
        try JJBoardCalibration(intersectionBounds: CGRect(x: 0, y: 0, width: 0, height: 400))
    }
    let calibration = try JJBoardCalibration(intersectionBounds: CGRect(x: 0, y: 0, width: 800, height: 900))
    #expect(throws: JJMouseInputError.invalidCoordinate("j0")) {
        try calibration.point(forICCS: "j0")
    }
    #expect(throws: JJMouseInputError.invalidCoordinate("90")) {
        try calibration.point(square: 90)
    }
}

@Test func visualGeometryMapsCurrentWindowBoundsToScreenCoordinates() throws {
    let geometry = JJVisualBoardGeometry(
        normalizedXLines: (0..<9).map { 0.1 + Double($0) * 0.1 },
        normalizedYLines: (0..<10).map { 0.2 + Double($0) * 0.06 },
        mirrored: false
    )
    let calibration = try geometry.mouseCalibration(
        inWindowFrame: CGRect(x: 100, y: 200, width: 500, height: 1000)
    )
    #expect(try calibration.point(forICCS: "a0") == CGPoint(x: 150, y: 400))
    #expect(try calibration.point(forICCS: "i9") == CGPoint(x: 550, y: 940))

    let mirrored = JJVisualBoardGeometry(
        normalizedXLines: geometry.normalizedXLines,
        normalizedYLines: geometry.normalizedYLines,
        mirrored: true
    )
    let rotated = try mirrored.mouseCalibration(
        inWindowFrame: CGRect(x: 100, y: 200, width: 500, height: 1000)
    )
    #expect(try rotated.point(forICCS: "a0") == CGPoint(x: 550, y: 940))
    #expect(try rotated.point(forICCS: "i9") == CGPoint(x: 150, y: 400))
}

@Test func visualGeometryPreservesMeasuredNonUniformIntersectionsForBothJJPlayerSides() throws {
    let xLines = [0.10, 0.205, 0.31, 0.415, 0.52, 0.625, 0.73, 0.835, 0.94]
    let yLines = [0.12, 0.195, 0.273, 0.354, 0.438, 0.525, 0.615, 0.708, 0.804, 0.905]
    let window = CGRect(x: 100, y: 200, width: 1_000, height: 900)

    let redGeometry = JJVisualBoardGeometry(
        normalizedXLines: xLines,
        normalizedYLines: yLines,
        mirrored: false
    )
    let redCalibration = try redGeometry.mouseCalibration(inWindowFrame: window)
    let redSource = try redCalibration.point(forICCS: "h7")
    let redTarget = try redCalibration.point(forICCS: "g7")
    #expect(abs(redSource.x - 935) < 0.01)
    #expect(abs(redSource.y - 837.2) < 0.01)
    #expect(abs(redTarget.x - 830) < 0.01)
    #expect(abs(redTarget.y - 837.2) < 0.01)

    let blackGeometry = JJVisualBoardGeometry(
        normalizedXLines: xLines,
        normalizedYLines: yLines,
        mirrored: true
    )
    let blackCalibration = try blackGeometry.mouseCalibration(inWindowFrame: window)
    let blackSource = try blackCalibration.point(forICCS: "h7")
    let blackTarget = try blackCalibration.point(forICCS: "g7")
    #expect(abs(blackSource.x - 305) < 0.01)
    #expect(abs(blackSource.y - 445.7) < 0.01)
    #expect(abs(blackTarget.x - 410) < 0.01)
    #expect(abs(blackTarget.y - 445.7) < 0.01)
}

@Test func mouseControllerClicksBothSquaresAndRequiresExpectedHash() async throws {
    let before = try mouseBoardSnapshot(sideToMove: "red", observedAt: 1)
    let after = try mouseBoardSnapshot(sideToMove: "black", observedAt: 2)
    let command = mouseCommand(before: before, after: after)
    let calibration = try JJBoardCalibration(intersectionBounds: CGRect(x: 0, y: 0, width: 800, height: 900))
    let poster = RecordingMousePoster()
    let controller = JJMouseController(
        poster: poster,
        permissionCheck: { true },
        interClickDelayNanoseconds: 0
    )

    let confirmed = try await controller.execute(
        command: command,
        calibration: calibration,
        target: backgroundMouseTarget,
        currentSnapshot: before,
        awaitStableSnapshot: { after }
    )
    #expect(confirmed == after)
    #expect(poster.points == [
        CGPoint(x: 400, y: 900),
        CGPoint(x: 400, y: 800),
    ])
    #expect(poster.clicks.allSatisfy { $0.target == backgroundMouseTarget })
}

@Test func mouseControllerAllowsJJToProcessPieceSelectionBeforeDestinationClick() {
    #expect(JJMouseController.defaultInterClickDelayNanoseconds == 300_000_000)
}

@Test func computerUsePosterConvertsScreenPointToWindowCoordinate() throws {
    let sender = RecordingMouseClickSender()
    let poster = JJComputerUseMousePoster(clickSender: sender)
    try poster.click(
        at: CGPoint(x: 4907, y: 826),
        target: backgroundMouseTarget
    )

    let click = try #require(sender.clicks.first)
    #expect(click.appID == "com.tencent.xinWeChat")
    #expect(click.x == 450)
    #expect(click.y == 662)
}

@Test func appleScriptPosterRejectsApplicationsOtherThanWeChat() {
    let poster = JJAppleScriptMousePoster()
    let wrongTarget = JJMouseInputTarget(
        processID: backgroundMouseTarget.processID,
        windowID: backgroundMouseTarget.windowID,
        applicationID: "com.example.other-app",
        windowFrame: backgroundMouseTarget.windowFrame
    )
    #expect(throws: JJMouseInputError.backgroundDriverFailed("AppleScript 输入仅允许微信应用")) {
        try poster.click(at: CGPoint(x: 4700, y: 500), target: wrongTarget)
    }
}

@Test func appleScriptPosterRejectsPointsOutsideTheJJWindow() {
    let poster = JJAppleScriptMousePoster()
    #expect(throws: JJMouseInputError.invalidCalibration) {
        try poster.click(at: CGPoint(x: 10, y: 10), target: backgroundMouseTarget)
    }
}

@Test func mouseControllerDoesNotClickWithoutPermissionOrMatchingSnapshot() async throws {
    let before = try mouseBoardSnapshot(sideToMove: "red", observedAt: 1)
    let after = try mouseBoardSnapshot(sideToMove: "black", observedAt: 2)
    let command = mouseCommand(before: before, after: after)
    let calibration = try JJBoardCalibration(intersectionBounds: CGRect(x: 0, y: 0, width: 800, height: 900))
    let poster = RecordingMousePoster()

    let denied = JJMouseController(
        poster: poster,
        permissionCheck: { false },
        interClickDelayNanoseconds: 0
    )
    await #expect(throws: JJMouseInputError.accessibilityPermissionRequired) {
        try await denied.execute(
            command: command,
            calibration: calibration,
            target: backgroundMouseTarget,
            currentSnapshot: before,
            awaitStableSnapshot: { after }
        )
    }
    #expect(poster.points.isEmpty)

    let wrongSnapshot = try mouseBoardSnapshot(sideToMove: "black", observedAt: 2)
    let allowed = JJMouseController(
        poster: poster,
        permissionCheck: { true },
        interClickDelayNanoseconds: 0
    )
    await #expect(throws: JJMouseInputError.snapshotMismatch) {
        try await allowed.execute(
            command: command,
            calibration: calibration,
            target: backgroundMouseTarget,
            currentSnapshot: wrongSnapshot,
            awaitStableSnapshot: { after }
        )
    }
    #expect(poster.points.isEmpty)
}

@Test func mouseControllerRejectsAConfirmationForTheWrongBoard() async throws {
    let before = try mouseBoardSnapshot(sideToMove: "red", observedAt: 1)
    let after = try mouseBoardSnapshot(sideToMove: "black", observedAt: 2)
    let wrongAfter = try mouseBoardSnapshot(sideToMove: "red", observedAt: 3)
    let controller = JJMouseController(
        poster: RecordingMousePoster(),
        permissionCheck: { true },
        interClickDelayNanoseconds: 0
    )
    await #expect(throws: JJMouseInputError.confirmationMismatch) {
        try await controller.execute(
            command: mouseCommand(before: before, after: after),
            calibration: JJBoardCalibration(intersectionBounds: CGRect(x: 0, y: 0, width: 800, height: 900)),
            target: backgroundMouseTarget,
            currentSnapshot: before,
            awaitStableSnapshot: { wrongAfter }
        )
    }
}

@Test func commandLineParserAcceptsOnlyStructuredBridgeCommands() throws {
    let before = try mouseBoardSnapshot(sideToMove: "red", observedAt: 1)
    let after = try mouseBoardSnapshot(sideToMove: "black", observedAt: 2)
    let command = mouseCommand(before: before, after: after)
    let data = try JSONEncoder().encode(command)
    let line = "JJ_BRIDGE_COMMAND " + String(data: data, encoding: .utf8)!

    #expect(try JJMoveCommand.decodeLine("ordinary log line") == nil)
    #expect(try JJMoveCommand.decodeLine(line) == command)
    #expect(throws: JJMouseInputError.invalidCommand("命令 JSON 无效")) {
        try JJMoveCommand.decodeLine("JJ_BRIDGE_COMMAND {not-json}")
    }
    let wrongType = JJMoveCommand(
        type: "wrong",
        requestId: command.requestId,
        gameID: command.gameID,
        mover: command.mover,
        from: command.from,
        to: command.to,
        beforeHash: command.beforeHash,
        expectedAfterHash: command.expectedAfterHash
    )
    let wrongData = try JSONEncoder().encode(wrongType)
    #expect(throws: JJMouseInputError.invalidCommand("命令字段无效")) {
        try JJMoveCommand.decodeLine("JJ_BRIDGE_COMMAND " + String(data: wrongData, encoding: .utf8)!)
    }
}

@Test func commandRunnerWaitsForExpectedSnapshotBeforeCompletingMove() async throws {
    let before = try mouseBoardSnapshot(sideToMove: "red", observedAt: 1)
    let after = try mouseBoardSnapshot(sideToMove: "black", observedAt: 2)
    let command = mouseCommand(before: before, after: after)
    let calibration = try JJBoardCalibration(intersectionBounds: CGRect(x: 0, y: 0, width: 800, height: 900))
    let poster = RecordingMousePoster()
    let controller = JJMouseController(
        poster: poster,
        permissionCheck: { true },
        interClickDelayNanoseconds: 0
    )
    let runner = JJMoveCommandRunner(mouseController: controller)
    await runner.updateSnapshot(before)

    let submission = Task {
        try await runner.submit(
            command: command,
            calibration: calibration,
            target: backgroundMouseTarget
        )
    }
    try await waitForClicks(poster)
    await runner.updateSnapshot(after)
    #expect(try await submission.value == after)
}

@Test func commandRunnerConfirmsTheAIIntermediateBoardButKeepsTheFastReplyAsLatestBaseline() async throws {
    var beforeBoard = Array<String?>(repeating: nil, count: 90)
    beforeBoard[4] = "k"
    beforeBoard[85] = "K"
    var afterAIBoard = beforeBoard
    afterAIBoard[85] = nil
    afterAIBoard[76] = "K" // 红方 e9-e8
    var afterReplyBoard = afterAIBoard
    afterReplyBoard[4] = nil
    afterReplyBoard[13] = "k" // 黑方 e0-e1

    func snapshot(_ board: [String?], _ side: String, _ observedAt: UInt64) throws -> BridgeSnapshot {
        try BridgeSnapshot(
            gameID: "mouse-game",
            board: board,
            sideToMove: side,
            phase: "playing",
            observedAt: observedAt,
            boardHash: board.map { $0 ?? "." }.joined() + ":" + side
        )
    }
    let before = try snapshot(beforeBoard, "red", 1)
    let aiIntermediate = try snapshot(afterAIBoard, "black", 2)
    let fastReplyFinal = try snapshot(afterReplyBoard, "red", 3)
    let command = JJMoveCommand(
        type: "jj.move",
        requestId: "fast-reply-request",
        gameID: before.gameID,
        mover: "red",
        from: "e9",
        to: "e8",
        beforeHash: before.boardHash,
        expectedAfterHash: aiIntermediate.boardHash
    )
    let poster = RecordingMousePoster()
    let runner = JJMoveCommandRunner(mouseController: JJMouseController(
        poster: poster,
        permissionCheck: { true },
        interClickDelayNanoseconds: 0
    ))
    await runner.updateSnapshot(before)

    let submission = Task {
        try await runner.submit(
            command: command,
            calibration: JJBoardCalibration(intersectionBounds: CGRect(x: 0, y: 0, width: 800, height: 900)),
            target: backgroundMouseTarget
        )
    }
    try await waitForClicks(poster)
    await runner.updateSnapshots([aiIntermediate, fastReplyFinal])

    #expect(try await submission.value == aiIntermediate)
    #expect(await runner.latestSnapshot() == fastReplyFinal)
}

@Test func commandRunnerDoesNotLoseAnIntermediateBoardThatArrivesBeforeWaitIsInstalled() async throws {
    var beforeBoard = Array<String?>(repeating: nil, count: 90)
    beforeBoard[4] = "k"
    beforeBoard[85] = "K"
    var afterAIBoard = beforeBoard
    afterAIBoard[85] = nil
    afterAIBoard[76] = "K"
    var afterReplyBoard = afterAIBoard
    afterReplyBoard[4] = nil
    afterReplyBoard[13] = "k"

    func snapshot(_ board: [String?], _ side: String, _ observedAt: UInt64) throws -> BridgeSnapshot {
        try BridgeSnapshot(
            gameID: "mouse-game",
            board: board,
            sideToMove: side,
            phase: "playing",
            observedAt: observedAt,
            boardHash: board.map { $0 ?? "." }.joined() + ":" + side
        )
    }
    let before = try snapshot(beforeBoard, "red", 1)
    let aiIntermediate = try snapshot(afterAIBoard, "black", 2)
    let fastReplyFinal = try snapshot(afterReplyBoard, "red", 3)
    let command = JJMoveCommand(
        type: "jj.move",
        requestId: "fast-reply-before-wait",
        gameID: before.gameID,
        mover: "red",
        from: "e9",
        to: "e8",
        beforeHash: before.boardHash,
        expectedAfterHash: aiIntermediate.boardHash
    )
    let poster = BlockingDestinationMousePoster()
    let runner = JJMoveCommandRunner(mouseController: JJMouseController(
        poster: poster,
        permissionCheck: { true },
        interClickDelayNanoseconds: 0
    ))
    await runner.updateSnapshot(before)
    let submission = Task {
        try await runner.submit(
            command: command,
            calibration: JJBoardCalibration(intersectionBounds: CGRect(x: 0, y: 0, width: 800, height: 900)),
            target: backgroundMouseTarget
        )
    }

    let destinationReached = await poster.waitForDestination(timeoutNanoseconds: 15_000_000_000)
    #expect(destinationReached)
    guard destinationReached else {
        poster.releaseDestination()
        _ = try? await submission.value
        return
    }
    // Simulate the screen-capture callback delivering both verified boards
    // before JJMouseController has returned from its destination click and
    // installed the asynchronous confirmation waiter.
    await runner.updateSnapshots([aiIntermediate, fastReplyFinal])
    poster.releaseDestination()

    #expect(try await submission.value == aiIntermediate)
    #expect(await runner.latestSnapshot() == fastReplyFinal)
}

@Test func commandRunnerTimesOutWithoutReplayingClicks() async throws {
    let before = try mouseBoardSnapshot(sideToMove: "red", observedAt: 1)
    let after = try mouseBoardSnapshot(sideToMove: "black", observedAt: 2)
    let command = mouseCommand(before: before, after: after)
    let calibration = try JJBoardCalibration(intersectionBounds: CGRect(x: 0, y: 0, width: 800, height: 900))
    let poster = RecordingMousePoster()
    let controller = JJMouseController(
        poster: poster,
        permissionCheck: { true },
        interClickDelayNanoseconds: 0
    )
    let runner = JJMoveCommandRunner(
        mouseController: controller,
        confirmationTimeoutNanoseconds: 5_000_000
    )
    await runner.updateSnapshot(before)

    await #expect(throws: JJMouseInputError.confirmationFailed) {
        try await runner.submit(
            command: command,
            calibration: calibration,
            target: backgroundMouseTarget
        )
    }
    #expect(poster.points.count == 2)
    #expect(poster.clicks.allSatisfy { $0.target == backgroundMouseTarget })
}

@Test func moveExecutionBudgetAllowsOnlyConfiguredConfirmedMoves() async {
    let budget = JJMoveExecutionBudget(maximumConfirmedMoves: 1)
    #expect(await budget.beginMove())
    #expect(!(await budget.beginMove()))
    #expect(!(await budget.finishMove(confirmed: false)))
    #expect(await budget.beginMove())
    #expect(await budget.finishMove(confirmed: true))
    #expect(await budget.confirmedMoveCount() == 1)
    #expect(!(await budget.beginMove()))
}

@Test func moveExecutionBudgetAllowsContinuousMovesWhenLimitIsZero() async {
    let budget = JJMoveExecutionBudget(maximumConfirmedMoves: 0)
    for _ in 0..<3 {
        #expect(await budget.beginMove())
        #expect(!(await budget.finishMove(confirmed: true)))
    }
    #expect(await budget.confirmedMoveCount() == 3)
}

@Test func moveExecutionBudgetDefaultsToContinuousPlay() async {
    let budget = JJMoveExecutionBudget()
    for _ in 0..<3 {
        #expect(await budget.beginMove())
        #expect(!(await budget.finishMove(confirmed: true)))
    }
    #expect(await budget.confirmedMoveCount() == 3)
}
