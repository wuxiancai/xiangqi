import CoreGraphics
import Foundation

public extension JJMoveCommand {
    static func decodeLine(_ line: String) throws -> JJMoveCommand? {
        let prefix = "JJ_BRIDGE_COMMAND "
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(prefix) else { return nil }
        guard let data = String(trimmed.dropFirst(prefix.count)).data(using: .utf8) else {
            throw JJMouseInputError.invalidCommand("命令不是 UTF-8")
        }
        let command: JJMoveCommand
        do {
            command = try JSONDecoder().decode(JJMoveCommand.self, from: data)
        } catch {
            throw JJMouseInputError.invalidCommand("命令 JSON 无效")
        }
        guard command.type == "jj.move",
              !command.requestId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !command.gameID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              command.mover == "red" || command.mover == "black",
              !command.beforeHash.isEmpty,
              !command.expectedAfterHash.isEmpty,
              command.beforeHash != command.expectedAfterHash else {
            throw JJMouseInputError.invalidCommand("命令字段无效")
        }
        return command
    }
}

private actor JJSnapshotConfirmationGate {
    private struct Expectation {
        let gameID: String
        let boardHash: String
    }

    private var expected: Expectation?
    private var continuation: CheckedContinuation<BridgeSnapshot, Error>?
    // Keep a short ordered history: an intermediate AI-after board can arrive
    // together with the opponent's fast reply before `wait()` is installed.
    private var recentSnapshots: [BridgeSnapshot] = []

    func observe(_ snapshot: BridgeSnapshot) {
        recentSnapshots.append(snapshot)
        if recentSnapshots.count > 16 {
            recentSnapshots.removeFirst(recentSnapshots.count - 16)
        }
        guard let expected,
              snapshot.gameID == expected.gameID,
              snapshot.boardHash == expected.boardHash,
              let continuation else {
            return
        }
        self.expected = nil
        self.continuation = nil
        continuation.resume(returning: snapshot)
    }

    func wait(
        expectedGameID: String,
        expectedBoardHash: String,
        timeoutNanoseconds: UInt64
    ) async throws -> BridgeSnapshot {
        guard expected == nil, continuation == nil else {
            throw JJMouseInputError.moveAlreadyPending
        }
        if let recentSnapshot = recentSnapshots.last(where: {
            $0.gameID == expectedGameID && $0.boardHash == expectedBoardHash
        }) {
            return recentSnapshot
        }
        expected = Expectation(gameID: expectedGameID, boardHash: expectedBoardHash)
        return try await withThrowingTaskGroup(of: BridgeSnapshot.self) { group in
            group.addTask {
                try await self.awaitExpected()
            }
            group.addTask {
                try await Task.sleep(nanoseconds: timeoutNanoseconds)
                throw JJMouseInputError.confirmationFailed
            }
            do {
                guard let snapshot = try await group.next() else {
                    throw JJMouseInputError.confirmationFailed
                }
                group.cancelAll()
                self.cancelExpected()
                return snapshot
            } catch {
                group.cancelAll()
                self.cancelExpected()
                throw error
            }
        }
    }

    private func awaitExpected() async throws -> BridgeSnapshot {
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
        }
    }

    private func cancelExpected() {
        guard let continuation else { return }
        expected = nil
        self.continuation = nil
        continuation.resume(throwing: JJMouseInputError.confirmationFailed)
    }
}

public actor JJMoveCommandRunner {
    public static let defaultConfirmationTimeoutNanoseconds: UInt64 = 30_000_000_000
    private let mouseController: JJMouseController
    private let confirmationTimeoutNanoseconds: UInt64
    private let confirmationGate = JJSnapshotConfirmationGate()
    private var currentSnapshot: BridgeSnapshot?
    private var busy = false

    public init(
        mouseController: JJMouseController,
        confirmationTimeoutNanoseconds: UInt64 = JJMoveCommandRunner.defaultConfirmationTimeoutNanoseconds
    ) {
        self.mouseController = mouseController
        self.confirmationTimeoutNanoseconds = confirmationTimeoutNanoseconds
    }

    public func updateSnapshot(_ snapshot: BridgeSnapshot) async {
        currentSnapshot = snapshot
        await confirmationGate.observe(snapshot)
    }

    /// Stage a complete ordered visual batch before waking an awaiting move.
    /// The latest command baseline is set to the final position first, while
    /// the confirmation gate still receives every intermediate ply in order.
    /// This prevents a one-move budget from pausing the session between an AI
    /// acknowledgement and the opponent's fast reply.
    public func updateSnapshots(_ snapshots: [BridgeSnapshot]) async {
        guard let latest = snapshots.last else { return }
        currentSnapshot = latest
        for snapshot in snapshots {
            await confirmationGate.observe(snapshot)
        }
    }

    public func latestSnapshot() -> BridgeSnapshot? {
        currentSnapshot
    }

    public func submit(
        command: JJMoveCommand,
        calibration: JJBoardCalibration,
        target: JJMouseInputTarget
    ) async throws -> BridgeSnapshot {
        guard !busy else { throw JJMouseInputError.moveAlreadyPending }
        guard let currentSnapshot else {
            throw JJMouseInputError.invalidCommand("尚未建立稳定棋盘快照")
        }
        busy = true
        defer { busy = false }
        return try await mouseController.execute(
            command: command,
            calibration: calibration,
            target: target,
            currentSnapshot: currentSnapshot
        ) {
            try await self.confirmationGate.wait(
                expectedGameID: command.gameID,
                expectedBoardHash: command.expectedAfterHash,
                timeoutNanoseconds: self.confirmationTimeoutNanoseconds
            )
        }
    }
}

/// Serializes real mouse moves and can stop the session after a bounded number
/// of game-confirmed moves. A posted click never consumes the budget by itself.
public actor JJMoveExecutionBudget {
    private let maximumConfirmedMoves: Int
    private var confirmedMoves = 0
    private var moveInFlight = false
    private var resultScreen = false

    public init(maximumConfirmedMoves: Int = 0) {
        self.maximumConfirmedMoves = max(0, maximumConfirmedMoves)
    }

    public func beginMove() -> Bool {
        guard !resultScreen, !moveInFlight,
              maximumConfirmedMoves == 0 || confirmedMoves < maximumConfirmedMoves else {
            return false
        }
        moveInFlight = true
        return true
    }

    /// Returns true once the configured number of moves has been confirmed by
    /// a matching post-move board snapshot.
    @discardableResult
    public func finishMove(confirmed: Bool) -> Bool {
        guard moveInFlight else {
            return maximumConfirmedMoves > 0 && confirmedMoves >= maximumConfirmedMoves
        }
        moveInFlight = false
        if confirmed { confirmedMoves += 1 }
        return maximumConfirmedMoves > 0 && confirmedMoves >= maximumConfirmedMoves
    }

    /// Result-page evidence fences the old session against any new move.
    public func markResultScreen() -> Bool {
        resultScreen = true
        return !moveInFlight
    }

    public func hasResultScreen() -> Bool { resultScreen }

    public func confirmedMoveCount() -> Int { confirmedMoves }
}
