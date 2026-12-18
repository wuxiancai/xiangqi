import Foundation
import ImageIO
import Testing
@testable import JJBridgeCore

private func visualTestStandardBoard() -> [String?] {
    var board = [String?](repeating: nil, count: 90)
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
    return board
}

@Test func boardOrientationInfersTheJJPlayersSide() {
    let xLines = (0..<9).map { Double($0) / 8 }
    let yLines = (0..<10).map { Double($0) / 9 }
    let redAtBottom = JJVisualBoardGeometry(
        normalizedXLines: xLines,
        normalizedYLines: yLines,
        mirrored: false
    )
    let blackAtBottom = JJVisualBoardGeometry(
        normalizedXLines: xLines,
        normalizedYLines: yLines,
        mirrored: true
    )
    #expect(redAtBottom.inferredJJUserSide == "red")
    #expect(blackAtBottom.inferredJJUserSide == "black")
}

private func visualTestFrame(
    board: [String?],
    width: Int = 616,
    height: Int = 1138,
    highlightSquares: Set<Int> = [],
    alternatePageChrome: Bool = false,
    depictPieceSides: Bool = false
) throws -> JJVisualFrame {
    let bytesPerRow = width * 4
    let boardX = Int((Double(width) * 40 / 616).rounded())
    let boardY = Int((Double(height) * 280 / 1138).rounded())
    let boardStep = Int((Double(width) * 67 / 616).rounded())
    let pieceRadius = Int((Double(width) * 27 / 616).rounded())
    var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)

    func setPixel(_ x: Int, _ y: Int, red: UInt8, green: UInt8, blue: UInt8) {
        guard x >= 0, x < width, y >= 0, y < height else { return }
        let index = y * bytesPerRow + x * 4
        pixels[index] = blue
        pixels[index + 1] = green
        pixels[index + 2] = red
        pixels[index + 3] = 255
    }

    for y in 0..<height {
        for x in 0..<width {
            setPixel(x, y, red: 130, green: 140, blue: 120)
        }
    }

    if alternatePageChrome {
        // Replace the header/footer while preserving the complete board,
        // including the outer half-square needed for edge pieces.
        for y in 0..<height where y < boardY - boardStep / 2 - 2
            || y > boardY + 9 * boardStep + boardStep / 2 + 2 {
            for x in 0..<width {
                let stripe = (x / 19 + y / 13).isMultiple(of: 2)
                setPixel(x, y, red: stripe ? 230 : 30,
                         green: stripe ? 165 : 40, blue: stripe ? 95 : 200)
            }
        }
    }

    for rank in 0...9 {
        let y = boardY + rank * boardStep
        for x in (boardX - 10)..<(boardX + 8 * boardStep + 10) {
            for offset in -1...1 {
                setPixel(x, y + offset, red: 42, green: 52, blue: 46)
            }
        }
    }
    for file in 0..<9 {
        let x = boardX + file * boardStep
        for y in (boardY - 10)..<(boardY + 9 * boardStep + 16) {
            for offset in -1...1 {
                setPixel(x + offset, y, red: 42, green: 52, blue: 46)
            }
        }
    }

    for rank in 0..<10 {
        for file in 0..<9 where board[rank * 9 + file] != nil {
            let centerX = boardX + file * boardStep
            let centerY = boardY + rank * boardStep
            for y in (centerY - pieceRadius)...(centerY + pieceRadius) {
                for x in (centerX - pieceRadius)...(centerX + pieceRadius) {
                    let dx = x - centerX
                    let dy = y - centerY
                    guard dx * dx + dy * dy <= pieceRadius * pieceRadius else { continue }
                    if depictPieceSides {
                        if board[rank * 9 + file]?.first?.isUppercase == true {
                            setPixel(x, y, red: 225, green: 151, blue: 108)
                        } else {
                            setPixel(x, y, red: 210, green: 178, blue: 108)
                        }
                    } else {
                        setPixel(x, y, red: 218, green: 174, blue: 106)
                    }
                }
            }
        }
    }
    for square in highlightSquares {
        guard (0..<90).contains(square) else { continue }
        let centerX = boardX + (square % 9) * boardStep
        let centerY = boardY + (square / 9) * boardStep
        let radius = max(4, pieceRadius / 3)
        for y in (centerY - radius)...(centerY + radius) {
            for x in (centerX - radius)...(centerX + radius) {
                let dx = x - centerX
                let dy = y - centerY
                guard dx * dx + dy * dy <= radius * radius else { continue }
                setPixel(x, y, red: 90, green: 220, blue: 110)
            }
        }
    }

    return try JJVisualFrame(
        width: width,
        height: height,
        bytesPerRow: bytesPerRow,
        pixels: pixels
    )
}

@Test func visualReaderIgnoresPageHeaderAndFooterChanges() throws {
    let standard = visualTestStandardBoard()
    var afterMove = standard
    afterMove[54] = nil
    afterMove[45] = "P"
    var recognitionCalls = 0
    let reader = JJVisualBoardReader(
        stabilityFrames: 2,
        enablePieceRecognition: true,
        recognitionOverride: { _ in
            recognitionCalls += 1
            return recognitionCalls == 1 ? standard : afterMove
        }
    )
    let initial = try #require(try reader.ingest(visualTestFrame(board: standard), observedAt: 1))
    #expect(initial.board == standard)
    let changedChrome = try visualTestFrame(board: standard, alternatePageChrome: true)
    for timestamp in 2...10 {
        #expect(try reader.ingest(changedChrome, observedAt: UInt64(timestamp)) == nil)
    }
    #expect(recognitionCalls == 1)
    let changedBoard = try visualTestFrame(board: afterMove, alternatePageChrome: true)
    var moved: BridgeSnapshot?
    for timestamp in 11...30 {
        if let snapshot = try reader.ingest(changedBoard, observedAt: UInt64(timestamp)) {
            moved = snapshot
            break
        }
    }
    #expect(moved?.board == afterMove)
    #expect(moved?.sideToMove == "black")
}

@Test func visualBoardValidationChecksGeneralsPieceCountsAndMovementRegions() throws {
    let standard = visualTestStandardBoard()
    try JJVisualBoardReader.validateRecognizedBoard(standard)

    var missingBlackGeneral = standard
    missingBlackGeneral[4] = nil
    do {
        try JJVisualBoardReader.validateRecognizedBoard(missingBlackGeneral)
        Issue.record("Expected a missing-general diagnostic")
    } catch let error as JJVisualBoardReaderError {
        guard case .lowConfidenceDiagnostic(let detail) = error else {
            Issue.record("Unexpected validation error: \(error.localizedDescription)")
            return
        }
        #expect(detail.contains("general=k"))
    }

    var impossibleElephant = standard
    impossibleElephant[2] = nil
    impossibleElephant[47] = "e"
    do {
        try JJVisualBoardReader.validateRecognizedBoard(impossibleElephant)
        Issue.record("Expected an invalid elephant-region diagnostic")
    } catch let error as JJVisualBoardReaderError {
        guard case .lowConfidenceDiagnostic(let detail) = error else {
            Issue.record("Unexpected validation error: \(error.localizedDescription)")
            return
        }
        #expect(detail.contains("elephantCrossedRiver"))
        #expect(detail.contains("elephantCrossedRiver"))
    }
}

@Test func visualPieceClassificationReportsDistanceMarginAndRejectionReason() {
    let accepted = JJVisualPieceClassification(
        code: "R", bestDistance: 0.21, runnerUpDistance: 0.31,
        distanceMargin: 0.10, accepted: true, rejection: nil
    )
    #expect(accepted.diagnostic.contains("distance=0.2100"))
    #expect(accepted.diagnostic.contains("runnerUp=0.3100"))
    #expect(accepted.diagnostic.contains("margin=0.1000"))
    #expect(accepted.confidenceBand == "high")
    #expect(accepted.diagnostic.contains("accepted=true"))

    let rejected = JJVisualPieceClassification(
        code: nil, bestDistance: 0.42, runnerUpDistance: 0.44,
        distanceMargin: 0.02, accepted: false, rejection: "ambiguous_top_two"
    )
    #expect(rejected.diagnostic.contains("piece=unknown"))
    #expect(rejected.diagnostic.contains("rejection=ambiguous_top_two"))
    #expect(rejected.confidenceBand == "low")
}

@Test func visualReaderTracksAStableMoveAndRecalibrates() throws {
    let standardBoard = visualTestStandardBoard()
    var movedBoard = standardBoard
    movedBoard[54] = nil
    movedBoard[45] = "P"
    let reader = JJVisualBoardReader(stabilityFrames: 2, enablePieceRecognition: false)

    let initial = try #require(try reader.ingest(visualTestFrame(board: standardBoard), observedAt: 1))
    #expect(initial.board == standardBoard)
    #expect(initial.sideToMove == "red")
    #expect(try reader.ingest(visualTestFrame(board: standardBoard), observedAt: 2) == nil)

    let movedFrame = try visualTestFrame(
        board: movedBoard,
        highlightSquares: [40, 41, 45]
    )
    let expectedAfterHash = movedBoard.map { $0 ?? "." }.joined() + ":black"
    try reader.expectMove(
        fromICCS: "a6",
        toICCS: "a5",
        expectedAfterHash: expectedAfterHash
    )
    #expect(try reader.ingest(movedFrame, observedAt: 3) == nil)
    let moved = try #require(try reader.ingest(movedFrame, observedAt: 4))
    #expect(moved.board == movedBoard)
    #expect(moved.sideToMove == "black")

    let geometry = try #require(reader.geometry())
    reader.prepareForRecalibration()
    #expect(try reader.ingest(movedFrame, observedAt: 5) == nil)
    let recalibratedGeometry = try #require(reader.geometry())
    #expect(zip(
        recalibratedGeometry.normalizedXLines,
        geometry.normalizedXLines
    ).allSatisfy { abs($0 - $1) < 0.002 })
    #expect(zip(
        recalibratedGeometry.normalizedYLines,
        geometry.normalizedYLines
    ).allSatisfy { abs($0 - $1) < 0.002 })
    #expect(try reader.ingest(movedFrame, observedAt: 6) == nil)

    let resizedFrame = try visualTestFrame(
        board: movedBoard,
        width: 493,
        height: 911
    )
    reader.prepareForRecalibration()
    #expect(try reader.ingest(resizedFrame, observedAt: 7) == nil)
    #expect(reader.geometry() != nil)
    #expect(try reader.ingest(resizedFrame, observedAt: 8) == nil)
}

@Test func visualReaderRejectsTwoPlyChangesInsteadOfGuessingEitherMove() throws {
    let standardBoard = visualTestStandardBoard()
    var afterRedMove = standardBoard
    afterRedMove[58] = nil // 红兵 e6
    afterRedMove[49] = "P" // -> e5
    var afterBlackReply = afterRedMove
    afterBlackReply[19] = nil // 黑炮 b2
    afterBlackReply[22] = "c" // -> e2

    let reader = JJVisualBoardReader(stabilityFrames: 2, enablePieceRecognition: false)
    let initial = try #require(try reader.ingest(visualTestFrame(board: standardBoard), observedAt: 1))
    #expect(initial.sideToMove == "red")
    let settledTwoPlyFrame = try visualTestFrame(board: afterBlackReply)
    #expect(try reader.ingest(settledTwoPlyFrame, observedAt: 2) == nil)
    #expect(throws: JJVisualBoardReaderError.self) {
        try reader.ingest(settledTwoPlyFrame, observedAt: 3)
    }
}

@Test func visualReaderPublishesExpectedAIMoveAndExactlyOneLegalFastReplyInOrder() throws {
    let standard = visualTestStandardBoard()
    var afterAI = standard
    afterAI[70] = nil // 红炮 h7
    afterAI[69] = "C" // -> g7
    var afterReply = afterAI
    afterReply[33] = nil // 黑兵 g3
    afterReply[42] = "p" // -> g4

    #expect(JJXiangqiRules.inferSingleMove(from: afterAI, to: afterReply, side: "black") != nil)
    var recognitionCalls = 0
    let reader = JJVisualBoardReader(
        stabilityFrames: 2,
        enablePieceRecognition: true,
        recognitionOverride: { _ in
            recognitionCalls += 1
            return recognitionCalls == 1 ? standard : afterReply
        }
    )
    let initial = try #require(try reader.ingest(visualTestFrame(board: standard), observedAt: 1))
    #expect(initial.board == standard)
    #expect(initial.sideToMove == "red")

    let expectedAIHash = afterAI.map { $0 ?? "." }.joined() + ":black"
    try reader.expectMove(fromICCS: "h7", toICCS: "g7", expectedAfterHash: expectedAIHash)

    let fastReplyFrame = try visualTestFrame(board: afterReply)
    var finalSnapshot: BridgeSnapshot?
    for timestamp in 2...10 {
        if let snapshot = try reader.ingest(fastReplyFrame, observedAt: UInt64(timestamp)) {
            finalSnapshot = snapshot
            break
        }
    }
    let final = try #require(finalSnapshot)
    #expect(final.board == afterReply)
    #expect(final.sideToMove == "red")

    let batch = reader.takeLastSnapshotBatch()
    #expect(batch.count == 2)
    #expect(batch[0].board == afterAI)
    #expect(batch[0].sideToMove == "black")
    #expect(batch[0].boardHash == expectedAIHash)
    #expect(batch[1].board == afterReply)
    #expect(batch[1].sideToMove == "red")
    #expect(batch[1].boardHash == final.boardHash)
}

@Test func visualReaderPublishesRedH7G7AndBlackB2E2DespiteChangingSelectionHighlights() throws {
    let standard = visualTestStandardBoard()
    var afterAI = standard
    afterAI[70] = nil // 红炮 h7
    afterAI[69] = "C" // -> g7
    var afterBlackReply = afterAI
    afterBlackReply[19] = nil // 黑炮 b2
    afterBlackReply[22] = "c" // -> e2

    #expect(JJXiangqiRules.inferSingleMove(
        from: afterAI,
        to: afterBlackReply,
        side: "black"
    ) != nil)

    var recognitionCalls = 0
    let reader = JJVisualBoardReader(
        stabilityFrames: 8,
        enablePieceRecognition: true,
        recognitionOverride: { _ in
            recognitionCalls += 1
            return recognitionCalls == 1 ? standard : afterBlackReply
        }
    )
    let initial = try #require(try reader.ingest(
        visualTestFrame(board: standard),
        observedAt: 1
    ))
    #expect(initial.board == standard)
    #expect(initial.sideToMove == "red")

    let expectedAIHash = afterAI.map { $0 ?? "." }.joined() + ":black"
    try reader.expectMove(
        fromICCS: "h7",
        toICCS: "g7",
        expectedAfterHash: expectedAIHash
    )

    var finalSnapshot: BridgeSnapshot?
    for frameIndex in 0..<16 {
        // Alternate UI-only highlight pixels so the combined raw-pixel
        // signature never reaches the normal eight-frame stability gate.
        let highlights: Set<Int> = frameIndex.isMultiple(of: 2)
            ? [19, 22]
            : [18, 20]
        let frame = try visualTestFrame(
            board: afterBlackReply,
            highlightSquares: highlights
        )
        if let snapshot = try reader.ingest(frame, observedAt: UInt64(frameIndex + 2)) {
            finalSnapshot = snapshot
            break
        }
    }

    let final = try #require(finalSnapshot)
    #expect(recognitionCalls >= 4)
    #expect(final.board == afterBlackReply)
    #expect(final.sideToMove == "red")
    let batch = reader.takeLastSnapshotBatch()
    #expect(batch.count == 2)
    #expect(batch[0].board == afterAI)
    #expect(batch[0].sideToMove == "black")
    #expect(batch[0].boardHash == expectedAIHash)
    #expect(batch[1].board == afterBlackReply)
    #expect(batch[1].sideToMove == "red")
}

@Test func visualReaderKeepsDetectingJJBlackReplyAfterChessRedMoveWasAlreadyConfirmed() throws {
    let standard = visualTestStandardBoard()
    var afterChessRed = standard
    afterChessRed[70] = nil // 红炮 h7
    afterChessRed[69] = "C" // -> g7
    var afterJJBlack = afterChessRed
    afterJJBlack[19] = nil // 黑炮 b2
    afterJJBlack[22] = "c" // -> e2

    #expect(JJXiangqiRules.inferSingleMove(
        from: afterChessRed,
        to: afterJJBlack,
        side: "black"
    ) != nil)

    var recognitionCalls = 0
    let reader = JJVisualBoardReader(
        stabilityFrames: 8,
        enablePieceRecognition: true,
        recognitionOverride: { _ in
            recognitionCalls += 1
            switch recognitionCalls {
            case 1: return standard
            case 2...4: return afterChessRed
            default: return afterJJBlack
            }
        }
    )
    let initial = try #require(try reader.ingest(
        visualTestFrame(board: standard),
        observedAt: 1
    ))
    #expect(initial.sideToMove == "red")
    try reader.expectMove(
        fromICCS: "h7",
        toICCS: "g7",
        expectedAfterHash: afterChessRed.map { $0 ?? "." }.joined() + ":black"
    )

    var chessRedConfirmed: BridgeSnapshot?
    for frameIndex in 0..<20 {
        let highlights: Set<Int> = frameIndex.isMultiple(of: 2) ? [19, 22] : [18, 20]
        let frame = try visualTestFrame(board: afterChessRed, highlightSquares: highlights)
        if let snapshot = try reader.ingest(frame, observedAt: UInt64(frameIndex + 2)) {
            chessRedConfirmed = snapshot
            break
        }
    }
    let redConfirmed = try #require(chessRedConfirmed)
    #expect(redConfirmed.board == afterChessRed)
    #expect(redConfirmed.sideToMove == "black")
    #expect(reader.expectedMoveDiagnostic() == nil)
    let redBatch = reader.takeLastSnapshotBatch()
    #expect(redBatch.count == 1)
    #expect(redBatch[0].boardHash == redConfirmed.boardHash)

    // The AI command is already confirmed and expectedMove is now nil. JJ's
    // black opponent moves afterwards while last-move/selection highlights
    // keep changing the pixel signature, which previously reinstated the
    // eight-identical-frame gate and lost the reply.
    var blackReplySnapshot: BridgeSnapshot?
    for frameIndex in 0..<20 {
        let highlights: Set<Int> = frameIndex.isMultiple(of: 2) ? [19, 22] : [18, 20]
        let frame = try visualTestFrame(board: afterJJBlack, highlightSquares: highlights)
        if let snapshot = try reader.ingest(frame, observedAt: UInt64(frameIndex + 30)) {
            blackReplySnapshot = snapshot
            break
        }
    }
    let blackConfirmed = try #require(blackReplySnapshot)
    #expect(blackConfirmed.board == afterJJBlack)
    #expect(blackConfirmed.sideToMove == "red")
    #expect(blackConfirmed.boardHash == afterJJBlack.map { $0 ?? "." }.joined() + ":red")
    let blackBatch = reader.takeLastSnapshotBatch()
    #expect(blackBatch.count == 1)
    #expect(blackBatch[0].board == afterJJBlack)
    #expect(blackBatch[0].sideToMove == "red")
    #expect(recognitionCalls == 7)
}

@Test func visualReaderConfirmsCaptureWhenDestinationFingerprintDoesNotChange() throws {
    let board = visualTestStandardBoard()
    var capturedBoard = board
    capturedBoard[64] = nil
    capturedBoard[19] = "C" // 吃掉原本位于目标格的黑炮，目标格仍保持占用状态。

    let reader = JJVisualBoardReader(stabilityFrames: 2, enablePieceRecognition: false)
    let initial = try #require(try reader.ingest(visualTestFrame(board: board), observedAt: 1))
    #expect(initial.board == board)

    let expectedAfterHash = capturedBoard.map { $0 ?? "." }.joined() + ":black"
    try reader.expectMove(
        fromICCS: "b7",
        toICCS: "b2",
        expectedAfterHash: expectedAfterHash
    )
    let capturedFrame = try visualTestFrame(board: capturedBoard, highlightSquares: [40, 41, 45])
    #expect(try reader.ingest(capturedFrame, observedAt: 2) == nil)
    let captured = try #require(try reader.ingest(capturedFrame, observedAt: 3))
    #expect(captured.board == capturedBoard)
    #expect(captured.sideToMove == "black")
    #expect(captured.boardHash == expectedAfterHash)
}

@Test func visualReaderReportsWhichExpectedMoveSquaresFailedToChange() throws {
    let board = visualTestStandardBoard()
    var selectedOnlyBoard = board
    selectedOnlyBoard[54] = nil
    let reader = JJVisualBoardReader(stabilityFrames: 2, enablePieceRecognition: false)
    _ = try #require(try reader.ingest(visualTestFrame(board: board), observedAt: 1))
    let expectedAfterHash = selectedOnlyBoard.enumerated().map { index, piece in
        index == 45 ? "P" : (piece ?? ".")
    }.joined() + ":black"
    try reader.expectMove(fromICCS: "a6", toICCS: "a5", expectedAfterHash: expectedAfterHash)

    let frame = try visualTestFrame(board: selectedOnlyBoard)
    #expect(try reader.ingest(frame, observedAt: 2) == nil)
    do {
        _ = try reader.ingest(frame, observedAt: 3)
        Issue.record("Expected a detailed visual-move diagnostic")
    } catch let error as JJVisualBoardReaderError {
        guard case .lowConfidenceDiagnostic(let detail) = error else {
            Issue.record("Unexpected visual error: \(error.localizedDescription)")
            return
        }
        #expect(detail.contains("expectedMove=a6-a5"))
        #expect(detail.contains("sourceEmpty=true"))
        #expect(detail.contains("targetOccupied=false"))
        #expect(detail.contains("occupancyChanges=[a6]"))
    }
}

@Test func visualReaderRequiresThreeConsecutiveMatchingFullBoardSamplesBeforePublishing() throws {
    let standardBoard = visualTestStandardBoard()
    var movedBoard = standardBoard
    movedBoard[54] = nil
    movedBoard[45] = "P"
    var recognitionCalls = 0
    let reader = JJVisualBoardReader(
        stabilityFrames: 2,
        enablePieceRecognition: true,
        recognitionOverride: { _ in
            recognitionCalls += 1
            if recognitionCalls == 1 { return standardBoard }
            return movedBoard
        }
    )
    _ = try #require(try reader.ingest(visualTestFrame(board: standardBoard), observedAt: 1))
    let expectedHash = movedBoard.map { $0 ?? "." }.joined() + ":black"
    try reader.expectMove(fromICCS: "a6", toICCS: "a5", expectedAfterHash: expectedHash)
    let movedFrame = try visualTestFrame(board: movedBoard)
    #expect(try reader.ingest(movedFrame, observedAt: 2) == nil)
    #expect(try reader.ingest(movedFrame, observedAt: 3) == nil)
    #expect(try reader.ingest(movedFrame, observedAt: 4) == nil)
    #expect(try reader.ingest(movedFrame, observedAt: 5) == nil)
    #expect(try reader.ingest(movedFrame, observedAt: 6) == nil)
    #expect(recognitionCalls == 3)
    let confirmed = try #require(try reader.ingest(movedFrame, observedAt: 7))
    #expect(confirmed.board == movedBoard)
    #expect(confirmed.sideToMove == "black")
}

@Test func visualReaderFailsClosedWhenSevenSamplesCannotReachConsecutiveConsensus() throws {
    let standardBoard = visualTestStandardBoard()
    var firstBoard = standardBoard
    firstBoard[54] = nil
    firstBoard[45] = "P"
    var secondBoard = standardBoard
    secondBoard[53] = nil
    secondBoard[44] = "P"
    var thirdBoard = standardBoard
    thirdBoard[56] = nil
    thirdBoard[47] = "P"
    var fourthBoard = standardBoard
    fourthBoard[58] = nil
    fourthBoard[49] = "P"
    var fifthBoard = standardBoard
    fifthBoard[60] = nil
    fifthBoard[51] = "P"
    let sampleBoards = [firstBoard, secondBoard, thirdBoard, fourthBoard, fifthBoard, standardBoard, firstBoard]
    var calls = 0
    let reader = JJVisualBoardReader(
        stabilityFrames: 2,
        enablePieceRecognition: true,
        recognitionOverride: { _ in
            if calls == 0 {
                calls += 1
                return standardBoard
            }
            let sample = sampleBoards[calls - 1]
            calls += 1
            return sample
        }
    )
    _ = try #require(try reader.ingest(visualTestFrame(board: standardBoard), observedAt: 1))
    let movedFrame = try visualTestFrame(board: firstBoard)
    for timestamp in 2...14 {
        #expect(try reader.ingest(movedFrame, observedAt: UInt64(timestamp)) == nil)
    }
    do {
        _ = try reader.ingest(movedFrame, observedAt: 15)
        Issue.record("Expected recognition consensus failure")
    } catch let error as JJVisualBoardReaderError {
        guard case .lowConfidenceDiagnostic(let detail) = error else {
            Issue.record("Unexpected recognition error: \(error.localizedDescription)")
            return
        }
        #expect(detail.contains("recognitionConsensus=failed"))
        #expect(detail.contains("attempts=7/7"))
    }
    #expect(calls == 8)
}

@Test func visualReaderRetriesLowConfidenceSamplesBeforeConsensus() throws {
    let standardBoard = visualTestStandardBoard()
    var movedBoard = standardBoard
    movedBoard[54] = nil
    movedBoard[45] = "P"
    var calls = 0
    let reader = JJVisualBoardReader(
        stabilityFrames: 2,
        enablePieceRecognition: true,
        recognitionOverride: { _ in
            calls += 1
            if calls == 1 { return standardBoard }
            if calls <= 3 {
                throw JJVisualBoardReaderError.lowConfidenceDiagnostic("synthetic_low_confidence")
            }
            return movedBoard
        }
    )
    _ = try #require(try reader.ingest(visualTestFrame(board: standardBoard), observedAt: 1))
    let expectedHash = movedBoard.map { $0 ?? "." }.joined() + ":black"
    try reader.expectMove(fromICCS: "a6", toICCS: "a5", expectedAfterHash: expectedHash)
    let movedFrame = try visualTestFrame(board: movedBoard)
    for timestamp in 2...10 {
        #expect(try reader.ingest(movedFrame, observedAt: UInt64(timestamp)) == nil)
    }
    let confirmed = try #require(try reader.ingest(movedFrame, observedAt: 11))
    #expect(calls == 6)
    #expect(confirmed.board == movedBoard)
}

@Test func visualReaderReusesOnlySquaresWithUnchangedVisualSignatures() throws {
    let previous = visualTestStandardBoard()
    var modelOutput = previous
    modelOutput[0] = nil // A transient model error on a visually unchanged square.
    modelOutput[54] = nil
    modelOutput[45] = "P"

    let reconciled = try JJVisualBoardReader.reconcileStableSquares(
        recognizedBoard: modelOutput,
        previousBoard: previous,
        unchangedSquareIndices: Set((0..<90).filter { $0 != 54 && $0 != 45 }),
        uncertainSquareIndices: [0]
    )
    var expected = previous
    expected[54] = nil
    expected[45] = "P"
    #expect(reconciled == expected)

    do {
        _ = try JJVisualBoardReader.reconcileStableSquares(
            recognizedBoard: modelOutput,
            previousBoard: previous,
            unchangedSquareIndices: Set((0..<90).filter { $0 != 54 && $0 != 45 }),
            uncertainSquareIndices: [45]
        )
        Issue.record("A low-confidence changed square must never be inferred from the previous board")
    } catch let error as JJVisualBoardReaderError {
        guard case .lowConfidenceDiagnostic(let detail) = error else {
            Issue.record("Unexpected stable-square fallback error: \(error.localizedDescription)")
            return
        }
        #expect(detail.contains("changedSquares=[a5]"))
    }
}

@Test func visualReaderRejectsIntermittentFourSquareReversalUntilThreeConsecutiveBoardsAgree() throws {
    let standard = visualTestStandardBoard()
    var moveA = standard
    moveA[58] = nil
    moveA[49] = "P"
    var moveB = standard
    moveB[56] = nil
    moveB[47] = "P"
    let samples = [moveA, moveB, moveA, moveB, moveB, moveB]
    var calls = 0
    let reader = JJVisualBoardReader(
        stabilityFrames: 2,
        enablePieceRecognition: true,
        recognitionOverride: { _ in
            calls += 1
            if calls == 1 { return standard }
            return samples[calls - 2]
        }
    )
    _ = try #require(try reader.ingest(visualTestFrame(board: standard), observedAt: 1))
    let visuallyChangedFrame = try visualTestFrame(board: moveA)
    for timestamp in 2...12 {
        #expect(try reader.ingest(visuallyChangedFrame, observedAt: UInt64(timestamp)) == nil)
    }
    #expect(calls == 6)
    let stable = try #require(try reader.ingest(visuallyChangedFrame, observedAt: 13))
    #expect(stable.board == moveB)
    #expect(stable.sideToMove == "black")
    #expect(calls == 7)
}

@Test func visualReaderDoesNotPublishAnUnverifiedInitialBoard() throws {
    let standardBoard = visualTestStandardBoard()
    var incorrectBoard = standardBoard
    incorrectBoard[54] = nil
    incorrectBoard[45] = "P"
    let reader = JJVisualBoardReader(
        stabilityFrames: 2,
        enablePieceRecognition: true,
        recognitionOverride: { _ in incorrectBoard }
    )
    do {
        _ = try reader.ingest(visualTestFrame(board: standardBoard), observedAt: 1)
        Issue.record("Expected initial board verification to fail")
    } catch let error as JJVisualBoardReaderError {
        guard case .lowConfidenceDiagnostic(let detail) = error else {
            Issue.record("Unexpected initial verification error: \(error.localizedDescription)")
            return
        }
        #expect(detail.contains("calibrationBoardCrossCheck=failed"))
    }
    #expect(reader.geometry() == nil)
}

@Test func visualReaderPublishesExactlyOneModelRecognizedMoveAndTogglesOnce() throws {
    let standard = visualTestStandardBoard()
    var afterOneMove = standard
    afterOneMove[58] = nil // 红兵 e6
    afterOneMove[49] = "P" // -> e5
    var recognitionCall = 0
    let reader = JJVisualBoardReader(
        stabilityFrames: 2,
        enablePieceRecognition: true,
        recognitionOverride: { _ in
            recognitionCall += 1
            return recognitionCall == 1 ? standard : afterOneMove
        }
    )
    let initial = try #require(try reader.ingest(visualTestFrame(board: standard), observedAt: 1))
    #expect(initial.sideToMove == "red")

    let movedFrame = try visualTestFrame(board: afterOneMove)
    var confirmed: BridgeSnapshot?
    for timestamp in 2..<12 {
        if let snapshot = try reader.ingest(movedFrame, observedAt: UInt64(timestamp)) {
            confirmed = snapshot
            break
        }
    }
    let moved = try #require(confirmed)
    #expect(moved.board == afterOneMove)
    #expect(moved.sideToMove == "black")
    #expect(moved.board[58] == nil)
    #expect(moved.board[49] == "P")
}

@Test func visualReaderPerformsAnIndependentFullBoardPreflightBeforeInput() throws {
    let standard = visualTestStandardBoard()
    var recognitionCall = 0
    let reader = JJVisualBoardReader(
        stabilityFrames: 2,
        enablePieceRecognition: true,
        recognitionOverride: { _ in
            recognitionCall += 1
            return standard
        }
    )
    let frame = try visualTestFrame(board: standard)
    let snapshot = try #require(try reader.ingest(frame, observedAt: 1))
    let verified = try reader.verifyCurrentPosition(frame, expected: snapshot)
    #expect(verified.board == standard)
    #expect(verified.boardHash == snapshot.boardHash)

    var staleCheckCall = 0
    var changedBoard = standard
    changedBoard[58] = nil
    changedBoard[49] = "P"
    let changedReader = JJVisualBoardReader(
        stabilityFrames: 2,
        enablePieceRecognition: true,
        recognitionOverride: { _ in
            staleCheckCall += 1
            return staleCheckCall == 1 ? standard : changedBoard
        }
    )
    let oldSnapshot = try #require(try changedReader.ingest(frame, observedAt: 1))
    #expect(throws: JJVisualBoardReaderError.self) {
        try changedReader.verifyCurrentPosition(frame, expected: oldSnapshot)
    }
}

@Test func paddiConfidenceAllowsBorderlineEmptySquaresButKeepsPieceThresholdStrict() {
    #expect(JJPaddiRecognitionWorker.accepts(rawClass: ".", confidence: 0.7947))
    #expect(JJPaddiRecognitionWorker.accepts(rawClass: ".", confidence: 0.78))
    #expect(!JJPaddiRecognitionWorker.accepts(rawClass: ".", confidence: 0.7799))
    #expect(JJPaddiRecognitionWorker.accepts(rawClass: "P", confidence: 0.80))
    #expect(!JJPaddiRecognitionWorker.accepts(rawClass: "P", confidence: 0.7999))
    #expect(!JJPaddiRecognitionWorker.accepts(rawClass: "x", confidence: 0.99))
    #expect(!JJPaddiRecognitionWorker.accepts(rawClass: ".", confidence: .nan))
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["JJ_PADDI_OFFLINE_DIAGNOSTIC"] == "1"))
func paddiTransportDiagnosticUsesRealWorkerWithoutWindowOrMouse() throws {
    let width = 616, height = 1138
    let frame = try JJVisualFrame(width: width, height: height, bytesPerRow: width * 4,
                                 pixels: Array(repeating: 120, count: width * height * 4))
    let xs = (0..<9).map { Double(40 + $0 * 67) / Double(width) }
    let ys = (0..<10).map { Double(280 + $0 * 67) / Double(height) }
    defer { JJPaddiRecognitionWorker.shared.shutdown() }
    for _ in 0..<2 {
        let result = try JJPaddiRecognitionWorker.shared.recognize(
            frame: frame, xLines: xs, yLines: ys, redAtTop: false
        )
        #expect(result.board.count == 90)
        #expect(result.diagnostics.count == 90)
    }
}

@Test func visualReaderRecognizesARealStandardOpeningFrame() throws {
    guard let fixture = ProcessInfo.processInfo.environment["JJ_VISUAL_FIXTURE"],
          !fixture.isEmpty else {
        return
    }
    let frame = try JJVisualFrame.load(contentsOf: fixture)
    let reader = JJVisualBoardReader(stabilityFrames: 2)
    let result = try reader.ingest(frame, observedAt: 100)
    let snapshot = try #require(result)

    #expect(snapshot.sideToMove == "red")
    #expect(snapshot.board.count == 90)
    #expect(snapshot.board[4] == "k")
    #expect(snapshot.board[85] == "K")
    #expect(snapshot.board[18 + 1] == "c")
    #expect(snapshot.board[63 + 1] == "C")
    #expect(snapshot.board[27] == "p")
    #expect(snapshot.board[54] == "P")
    let geometry = try #require(reader.geometry())
    #expect(geometry.normalizedXLines.count == 9)
    #expect(geometry.normalizedYLines.count == 10)
    #expect(geometry.normalizedBounds.minX > 0)
    #expect(geometry.normalizedBounds.maxY < 1)
    let repeated = try reader.ingest(frame, observedAt: 101)
    #expect(repeated == nil)
    let started = ContinuousClock.now
    for timestamp in 102..<122 {
        let unchanged = try reader.ingest(frame, observedAt: UInt64(timestamp))
        #expect(unchanged == nil)
    }
    let elapsed = started.duration(to: .now)
    #expect(elapsed / 20 < .milliseconds(20))

    reader.prepareForRecalibration()
    let recalibrated = try reader.ingest(frame, observedAt: 150)
    #expect(recalibrated == nil)
    #expect(reader.geometry() == geometry)

    if let changedFixture = ProcessInfo.processInfo.environment["JJ_VISUAL_CHANGED_FIXTURE"],
       !changedFixture.isEmpty {
        let changedFrame = try JJVisualFrame.load(contentsOf: changedFixture)
        do {
            for timestamp in 200..<212 {
                _ = try reader.ingest(changedFrame, observedAt: UInt64(timestamp))
            }
            Issue.record("A two-ply frame must not be accepted as one move")
        } catch let error as JJVisualBoardReaderError {
            guard case .lowConfidenceDiagnostic(let detail) = error else {
                Issue.record("Unexpected changed-frame error: \(error.localizedDescription)")
                return
            }
            #expect(detail.contains("singleMove=failed"))
            #expect(detail.contains("changedSquares=[b2,e2,e5,e6]"))
        }
    }

    if let scaledFixture = ProcessInfo.processInfo.environment["JJ_VISUAL_SCALED_FIXTURE"],
       !scaledFixture.isEmpty {
        let scaledFrame = try JJVisualFrame.load(contentsOf: scaledFixture)
        let scaledReader = JJVisualBoardReader(stabilityFrames: 1)
        let scaledResult = try scaledReader.ingest(scaledFrame, observedAt: 300)
        let scaledSnapshot = try #require(scaledResult)
        #expect(scaledSnapshot.board[4] == "k")
        #expect(scaledSnapshot.board[85] == "K")
        #expect(scaledSnapshot.board == snapshot.board)
    }

    if let midgameFixture = ProcessInfo.processInfo.environment["JJ_VISUAL_MIDGAME_FIXTURE"],
       !midgameFixture.isEmpty {
        let midgameFrame = try JJVisualFrame.load(contentsOf: midgameFixture)
        let midgameReader = JJVisualBoardReader(stabilityFrames: 1)
        let midgameResult = try midgameReader.ingest(midgameFrame, observedAt: 400)
        let midgame = try #require(midgameResult)
        #expect(midgame.board[42] == "p")
        #expect(midgame.board[69] == "H")
        #expect(midgame.board[80] == nil)
    }
}

@Test func seededMidgameReaderAcceptsExactlyOneOpponentReplyDuringCalibration() throws {
    var seeded = visualTestStandardBoard()
    // Confirmed red move h7-e7: move the red cannon from h7 to e7.
    seeded[7 * 9 + 4] = seeded[7 * 9 + 7]
    seeded[7 * 9 + 7] = nil

    var observed = seeded
    // The black side may already have replied h0-g2 while the previous
    // bridge was stopped. Accept this only as one complete legal-side
    // relocation, never as an arbitrary board mismatch.
    observed[2 * 9 + 6] = observed[0 * 9 + 7]
    observed[0 * 9 + 7] = nil
    let frame = try visualTestFrame(board: observed)
    let reader = try JJVisualBoardReader(
        stabilityFrames: 2,
        initialBoard: seeded,
        initialSideToMove: "black",
        recognitionOverride: { _ in observed }
    )

    let snapshot = try #require(try reader.ingest(frame, observedAt: 100))
    #expect(snapshot.board == observed)
    #expect(snapshot.sideToMove == "red")
    #expect(snapshot.board[0 * 9 + 7] == nil)
    #expect(snapshot.board[2 * 9 + 6] == "h")
}

@Test func standardOpeningSeedRecognizesAnAlreadyPlayedRedFirstMoveAndSetsBlackToMove() throws {
    let standard = visualTestStandardBoard()
    var afterRedFirstMove = standard
    // JJ red has already moved the left cannon b7-f7 (equivalent to the
    // screenshot's visually rotated b2-d2 move).
    afterRedFirstMove[7 * 9 + 5] = afterRedFirstMove[7 * 9 + 1]
    afterRedFirstMove[7 * 9 + 1] = nil

    let reader = try JJVisualBoardReader(
        stabilityFrames: 2,
        initialBoard: standard,
        initialSideToMove: "red",
        recognitionOverride: { _ in afterRedFirstMove }
    )
    let snapshot = try #require(try reader.ingest(
        visualTestFrame(board: afterRedFirstMove),
        observedAt: 100
    ))

    #expect(snapshot.board == afterRedFirstMove)
    #expect(snapshot.sideToMove == "black")
    #expect(snapshot.boardHash == afterRedFirstMove.map { $0 ?? "." }.joined() + ":black")
    #expect(reader.takeLastSnapshotBatch().map(\.board) == [afterRedFirstMove])
}

@Test func seededMidgameReaderConfirmsAnUnchangedArbitraryPosition() throws {
    var seeded = visualTestStandardBoard()
    seeded[7 * 9 + 4] = seeded[7 * 9 + 7]
    seeded[7 * 9 + 7] = nil
    var observed = seeded
    observed[2 * 9 + 6] = observed[0 * 9 + 7]
    observed[0 * 9 + 7] = nil
    let frame = try visualTestFrame(board: observed)
    let reader = try JJVisualBoardReader(
        stabilityFrames: 2,
        initialBoard: observed,
        initialSideToMove: "red",
        recognitionOverride: { _ in observed }
    )

    let snapshot = try #require(try reader.ingest(frame, observedAt: 100))
    #expect(snapshot.board == observed)
    #expect(snapshot.sideToMove == "red")
    #expect(snapshot.boardHash == observed.map { $0 ?? "." }.joined() + ":red")
}

@Test func visualReaderStartsFromAnUnseededArbitraryPosition() throws {
    var observed = visualTestStandardBoard()
    observed[7 * 9 + 4] = observed[7 * 9 + 7]
    observed[7 * 9 + 7] = nil
    observed[2 * 9 + 6] = observed[0 * 9 + 7]
    observed[0 * 9 + 7] = nil
    let frame = try visualTestFrame(board: observed)
    let reader = JJVisualBoardReader(
        stabilityFrames: 1,
        enablePieceRecognition: true,
        recognitionOverride: { _ in observed }
    )

    let snapshot = try #require(try reader.ingest(frame, observedAt: 100))
    #expect(snapshot.board == observed)
    #expect(snapshot.sideToMove == "red")
}

@Test func seededRecoveryRejectsTwoPlyChangesInsteadOfGuessing() throws {
    let seeded = visualTestStandardBoard()
    var observed = seeded
    // Red cannon h7-e7 followed by black horse h0-g2.
    observed[7 * 9 + 4] = observed[7 * 9 + 7]
    observed[7 * 9 + 7] = nil
    observed[2 * 9 + 6] = observed[0 * 9 + 7]
    observed[0 * 9 + 7] = nil
    let frame = try visualTestFrame(board: observed)
    let reader = try JJVisualBoardReader(
        stabilityFrames: 2,
        initialBoard: seeded,
        initialSideToMove: "red",
        recognitionOverride: { _ in observed }
    )

    do {
        _ = try reader.ingest(frame, observedAt: 100)
        Issue.record("Expected two-ply seed recovery to fail closed")
    } catch let error as JJVisualBoardReaderError {
        guard case .lowConfidenceDiagnostic(let detail) = error else {
            Issue.record("Unexpected seed recovery error: \(error.localizedDescription)")
            return
        }
        #expect(detail.contains("multiple_square_changes"))
        #expect(detail.contains("changedCount=4"))
    }
}

@Test func seededReaderRejectsAnInvalidInitialBoard() throws {
    var invalid = visualTestStandardBoard()
    invalid[4] = nil
    do {
        _ = try JJVisualBoardReader(
            stabilityFrames: 1,
            initialBoard: invalid,
            initialSideToMove: "red",
            recognitionOverride: { _ in visualTestStandardBoard() }
        )
        Issue.record("Expected invalid seed to be rejected")
    } catch let error as JJVisualBoardReaderError {
        guard case .lowConfidenceDiagnostic(let detail) = error else {
            Issue.record("Unexpected invalid seed error: \(error.localizedDescription)")
            return
        }
        #expect(detail.contains("general=k"))
    }
}

@Test func seededRecoveryRecognizesAStandardNewGameInsteadOfInterpretingItAsAMove() throws {
    // A valid, non-standard seed from the previous game.
    var seededBoard = visualTestStandardBoard()
    seededBoard[54] = nil
    seededBoard[45] = "P"
    let standardBoard = visualTestStandardBoard()
    let reader = try JJVisualBoardReader(
        stabilityFrames: 2,
        initialBoard: seededBoard,
        initialSideToMove: "black",
        recognitionOverride: { _ in standardBoard }
    )
    let reset = try #require(try reader.ingest(visualTestFrame(board: standardBoard), observedAt: 1))
    #expect(reset.board == standardBoard)
    #expect(reset.sideToMove == "red")
    #expect(reset.boardHash == standardBoard.map { $0 ?? "." }.joined() + ":red")
    #expect(reader.takeLastSnapshotBatch().map(\.board) == [standardBoard])
}

@Test func automaticOpeningResetRequiresExactStableOpeningAndRetiresOldSnapshot() throws {
    for flipped in [false, true] {
        let standard = visualTestStandardBoard()
        var moved = standard
        moved[54] = nil
        moved[45] = "P"
        var classified = standard
        let reader = JJVisualBoardReader(stabilityFrames: 2, enablePieceRecognition: true,
            recognitionOverride: { _ in classified })
        reader.openingResetEnabled = true
        _ = try #require(try reader.ingest(visualTestFrame(board: standard), observedAt: 1))
        classified = moved
        let movedFrame = try visualTestFrame(board: moved)
        var confirmed: BridgeSnapshot?
        for time in 2...25 {
            if let snapshot = try reader.ingest(movedFrame, observedAt: UInt64(time)) {
                confirmed = snapshot
                break
            }
        }
        #expect(confirmed?.board == moved)
        #expect(!reader.openingResetDetected)
        // All 32 pieces are already present in the previous position.
        classified = standard
        let opening = try visualTestFrame(board: flipped ? Array(standard.reversed()) : standard)
        #expect(try reader.ingest(opening, observedAt: 26) == nil)
        #expect(!reader.openingResetDetected)
        for time in 27...50 {
            #expect(try reader.ingest(opening, observedAt: UInt64(time)) == nil)
            if reader.openingResetDetected { break }
        }
        #expect(reader.openingResetDetected)
        let previous = try #require(confirmed)
        #expect(reader.positionDiagnostic().contains(previous.boardHash))
        #expect(reader.takeLastSnapshotBatch().isEmpty)
    }
}

@Test func offlineCapturedPositionRecognizesStableOpeningEvenAfterFirstMove() throws {
    for firstMovePlayed in [true, false] {
        let standard = visualTestStandardBoard()
        var previous = standard
        previous[27] = nil
        previous[54] = nil
        var classified = previous
        let reader = try JJVisualBoardReader(initialBoard: previous, initialSideToMove: "red",
            recognitionOverride: { _ in classified })
        reader.openingResetEnabled = true
        let initial = try visualTestFrame(board: previous)
        var confirmed: BridgeSnapshot?
        for time in 1...25 {
            if let snapshot = try reader.ingest(initial, observedAt: UInt64(time)) {
                confirmed = snapshot
                break
            }
        }
        #expect(confirmed?.board == previous)
        #expect(!reader.openingResetDetected)
        classified = standard
        if firstMovePlayed { classified[54] = nil; classified[45] = "P" }
        let opening = try visualTestFrame(board: classified)
        #expect(try reader.ingest(opening, observedAt: 26) == nil)
        #expect(!reader.openingResetDetected)
        for time in 27...55 {
            #expect(try reader.ingest(opening, observedAt: UInt64(time)) == nil)
            if reader.openingResetDetected { break }
        }
        #expect(reader.openingResetDetected)
    }
}

@Test func legalReturnToStandardOpeningIsNotAnAutomaticReset() throws {
    let standard = visualTestStandardBoard()
    var classified = standard
    let reader = JJVisualBoardReader(stabilityFrames: 2, enablePieceRecognition: true,
        recognitionOverride: { _ in classified })
    reader.openingResetEnabled = true
    _ = try #require(try reader.ingest(visualTestFrame(board: standard), observedAt: 1))
    var time: UInt64 = 2
    for (from, to) in [(82, 65), (1, 20), (65, 82), (20, 1)] {
        classified[to] = classified[from]
        classified[from] = nil
        let frame = try visualTestFrame(board: classified)
        var snapshot: BridgeSnapshot?
        for _ in 0..<30 {
            snapshot = try reader.ingest(frame, observedAt: time)
            time += 1
            if snapshot != nil { break }
        }
        #expect(snapshot?.board == classified)
        #expect(!reader.openingResetDetected)
    }
    #expect(classified == standard)
}

@Test func flippedTournamentOpeningUsesFreshGrid() throws {
    func frame(_ name: String) throws -> JJVisualFrame {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "jpg", subdirectory: "Fixtures"))
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try JJVisualFrame(cgImage: #require(CGImageSourceCreateImageAtIndex(source, 0, nil)))
    }
    // Reconstruct the old orientation with two pawns removed and a shifted grid.
    // The next frame contains only the board from the reported screenshot.
    var previous = visualTestStandardBoard()
    previous[31] = nil
    previous[58] = nil
    let reader = try JJVisualBoardReader(initialBoard: previous, initialSideToMove: "red")
    reader.openingResetEnabled = true
    let oldFrame = try frame("rematch-previous")
    let snapshot = try #require(try reader.ingest(oldFrame))
    #expect(snapshot.board == previous)
    #expect(reader.geometry()?.mirrored == true)
    let opening = try frame("rematch-next")
    for _ in 0..<50 {
        _ = try? reader.ingest(opening)
        #expect(reader.takeLastSnapshotBatch().isEmpty)
        if reader.openingResetDetected { break }
    }
    #expect(reader.openingResetDetected)
    #expect(reader.positionDiagnostic().contains(snapshot.boardHash))

    let nextReader = try JJVisualBoardReader(initialBoard: visualTestStandardBoard(), initialSideToMove: "red")
    let next = try #require(try nextReader.ingest(opening))
    #expect(next.gameID != snapshot.gameID)
    #expect(next.board == visualTestStandardBoard())
    #expect(nextReader.geometry()?.inferredJJUserSide == "red")
}

@Test func blackPawnCaptureUnderLastMoveHighlight() throws {
    let url = try #require(Bundle.module.url(forResource: "black-pawn-capture", withExtension: "png", subdirectory: "Fixtures"))
    let frame = try JJVisualFrame.load(contentsOf: url.path)
    let result = try JJPaddiRecognitionWorker.shared.recognize(frame: frame,
        xLines: (0..<9).map { (50 + Double($0) * 82) / Double(frame.width) },
        yLines: (0..<10).map { (375 + Double($0) * 703 / 9) / Double(frame.height) },
        redAtTop: false)
    let before = ".r..kae......a...r.c..ec..hp..RC.p.p...h.......p...PH.P.P.P...P..H....C......R.....EAKAE..".map { $0 == "." ? nil : String($0) }
    var expected = before
    expected[47] = nil
    expected[56] = "p"
    #expect(result.uncertainSquares.isEmpty)
    #expect(result.board == expected)
    func color(_ square: Int) -> String? {
        JJVisualBoardReader.visiblePieceSide(frame: frame, centerX: 50 + Double(square % 9) * 82,
            centerY: 375 + Double(square / 9) * 703 / 9, xStep: 82, yStep: 703 / 9)
    }
    #expect(color(56) == "black") // pawn on the highlighted capture square
    #expect(color(87) == "red") // red elephant on g9 in the fixture
    #expect(color(47) == nil) // the vacated source square
}

@Test func continueGameRechecksEvenWhenFrameSignatureHasNotChanged() throws {
    let board = visualTestStandardBoard()
    let frame = try visualTestFrame(board: board)
    var observed = board
    let reader = JJVisualBoardReader(stabilityFrames: 2, enablePieceRecognition: true,
                                     recognitionOverride: { _ in observed })
    let initial = try #require(try reader.ingest(frame, observedAt: 1))
    reader.requestCurrentGameRead(gameID: "old-game")
    #expect(try reader.ingest(frame, observedAt: 2) == nil)
    for moved in [false, true] {
        if moved {
            observed[58] = nil
            observed[49] = "P"
        }
        reader.requestCurrentGameRead(gameID: initial.gameID)
        var published: [BridgeSnapshot] = []
        for tick in 0..<16 {
            if let snapshot = try reader.ingest(frame, observedAt: UInt64((moved ? 20 : 3) + tick)) {
                published.append(snapshot)
            }
        }
        #expect(published.count == 1)
        #expect(published.first?.gameID == initial.gameID)
        #expect(published.first?.board == observed)
        #expect(published.first?.sideToMove == (moved ? "black" : "red"))
    }
}


@Test func uncertainBlackPawnLandingNeedsIndependentEvidenceAndOneLegalMove() throws {
    // Board immediately before the logged missed c6–d6 black pawn step.
    let before = "r.c.kae......a........ec...p.......p...r.......R...H..P.p.....P....C...E..........REAKA...".map { $0 == "." ? nil : String($0) }
    let source = 6 * 9 + 2
    let target = 6 * 9 + 3
    var partial = before
    partial[source] = nil
    var after = partial
    after[target] = "p"
    let stable = Set(0..<90).subtracting([source, target])
    let resolved = try JJVisualBoardReader.reconcileTrackedSample(
        recognizedBoard: partial, previousBoard: before, unchangedSquareIndices: stable,
        uncertainSquareIndices: [target], classes: after.map { $0 ?? "." }.joined(),
        sideToMove: "black", isOccupied: { $0 == target }
    )
    #expect(resolved == after)
    // The bad frame may favor empty despite the sample showing an occupied
    // square. Allow that disagreement only after two matching earlier reads.
    let blankClass = partial.map { $0 ?? "." }.joined()
    let corroborated = try JJVisualBoardReader.reconcileTrackedSample(
        recognizedBoard: partial, previousBoard: before, unchangedSquareIndices: stable,
        uncertainSquareIndices: [target], classes: blankClass, sideToMove: "black",
        corroboratingBoard: after, isOccupied: { $0 == target }
    )
    #expect(corroborated == after)
    #expect(throws: JJVisualBoardReaderError.self) {
        try JJVisualBoardReader.reconcileTrackedSample(
            recognizedBoard: partial, previousBoard: before, unchangedSquareIndices: stable,
            uncertainSquareIndices: [target], classes: blankClass,
            sideToMove: "black", isOccupied: { $0 == target }
        )
    }
    #expect(throws: JJVisualBoardReaderError.self) {
        try JJVisualBoardReader.reconcileTrackedSample(
            recognizedBoard: partial, previousBoard: before, unchangedSquareIndices: stable,
            uncertainSquareIndices: [target], classes: after.map { $0 ?? "." }.joined(),
            sideToMove: "black", isOccupied: { _ in false }
        )
    }
    #expect(throws: JJVisualBoardReaderError.self) {
        try JJVisualBoardReader.reconcileTrackedSample(
            recognizedBoard: partial, previousBoard: before, unchangedSquareIndices: stable,
            uncertainSquareIndices: [target], classes: after.map { $0 ?? "." }.joined(),
            sideToMove: "red", isOccupied: { $0 == target }
        )
    }
    var disagreeingClasses = after.map { $0 ?? "." }
    disagreeingClasses[target] = "P"
    #expect(throws: JJVisualBoardReaderError.self) {
        try JJVisualBoardReader.reconcileTrackedSample(
            recognizedBoard: partial, previousBoard: before, unchangedSquareIndices: stable,
            uncertainSquareIndices: [target], classes: disagreeingClasses.joined(),
            sideToMove: "black", isOccupied: { $0 == target }
        )
    }
    #expect(throws: JJVisualBoardReaderError.self) {
        try JJVisualBoardReader.reconcileTrackedSample(
            recognizedBoard: partial, previousBoard: before, unchangedSquareIndices: stable,
            uncertainSquareIndices: [source, target], classes: after.map { $0 ?? "." }.joined(),
            sideToMove: "black", isOccupied: { $0 == target }
        )
    }
}


@Test func zeroPlyTimeoutThenFlippedOpeningRetiresTheOldGame() throws {
    let standard = visualTestStandardBoard()
    let oldFrame = try visualTestFrame(board: Array(standard.reversed()), depictPieceSides: true)
    let nextFrame = try visualTestFrame(board: standard, depictPieceSides: true)
    for recalibrate in [false, true] {
        let reader = try JJVisualBoardReader(stabilityFrames: 2, initialBoard: standard,
            initialSideToMove: "red", recognitionOverride: { _ in standard })
        reader.openingResetEnabled = true
        let old = try #require(try reader.ingest(oldFrame, observedAt: 1_000))
        #expect(reader.geometry()?.mirrored == true)
        #expect(old.sideToMove == "red")
        for time in 1_001...1_008 {
            #expect(try reader.ingest(oldFrame, observedAt: UInt64(time)) == nil)
            #expect(!reader.openingResetDetected)
        }
        if recalibrate { reader.prepareForRecalibration() }
        #expect(try reader.ingest(nextFrame, observedAt: 2_000) == nil)
        #expect(!reader.openingResetDetected)
        for tick in 1...26 {
            #expect(try reader.ingest(nextFrame, observedAt: UInt64(2_000 + tick * 534)) == nil)
            #expect(reader.takeLastSnapshotBatch().isEmpty)
            if reader.openingResetDetected { break }
        }
        #expect(reader.openingResetDetected)
        #expect(reader.positionDiagnostic().contains(old.boardHash))
    }
}

@Test func zeroPlySameOrientationAndNormalFirstMoveAreNotNewGames() throws {
    let standard = visualTestStandardBoard()
    var classified = standard
    let reader = JJVisualBoardReader(stabilityFrames: 2, enablePieceRecognition: true,
        recognitionOverride: { _ in classified })
    reader.openingResetEnabled = true
    let initial = try visualTestFrame(board: standard, depictPieceSides: true)
    let old = try #require(try reader.ingest(initial, observedAt: 1))
    #expect(reader.geometry()?.mirrored == false)
    let transientFlip = try visualTestFrame(board: Array(standard.reversed()), depictPieceSides: true)
    #expect(try reader.ingest(transientFlip, observedAt: 2) == nil)
    #expect(try reader.ingest(transientFlip, observedAt: 3) == nil)
    for time in 4...12 { #expect(try reader.ingest(initial, observedAt: UInt64(time)) == nil) }
    #expect(!reader.openingResetDetected)
    classified[54] = nil
    classified[45] = "P"
    let normalFirstMove = try visualTestFrame(board: classified, depictPieceSides: true)
    var next: BridgeSnapshot?
    for time in 13...40 {
        next = try reader.ingest(normalFirstMove, observedAt: UInt64(time))
        if next != nil { break }
    }
    #expect(next?.gameID == old.gameID)
    #expect(next?.board == classified)
    #expect(next?.sideToMove == "black")
    #expect(!reader.openingResetDetected)
}

@Test func uncertainCaptureOnLastRankNeedsTheRightGlyphAndIndependentColor() throws {
    // Last published position in the reported 17:45 game. The opposing
    // black pawn captured the red elephant on g9 before the round timed out.
    let before = "..rakaer............cC...c.p.p.C...p..e..R.....PH.....P...P...P...............p...REAKAE..".map { $0 == "." ? nil : String($0) }
    let source = 8 * 9 + 6
    let target = 9 * 9 + 6
    #expect(before[source] == "p")
    #expect(before[target] == "E")
    var partial = before
    partial[source] = nil
    partial[target] = nil
    var after = partial
    after[target] = "p"
    let stable = Set(0..<90).subtracting([source, target])
    let classes = after.map { $0 ?? "." }.joined()
    func resolve(rawClasses: String = classes, observedSide: String?, sourceStillOccupied: Bool = false,
                 otherUncertain: Set<Int> = []) throws -> [String?] {
        try JJVisualBoardReader.reconcileTrackedSample(
            recognizedBoard: partial, previousBoard: before, unchangedSquareIndices: stable,
            uncertainSquareIndices: Set([target]).union(otherUncertain), classes: rawClasses,
            sideToMove: "black", isOccupied: { $0 == target || (sourceStillOccupied && $0 == source) },
            visiblePieceSide: { _ in observedSide }
        )
    }
    #expect(try resolve(observedSide: "black") == after)
    #expect(throws: JJVisualBoardReaderError.self) { try resolve(observedSide: "red") }
    #expect(throws: JJVisualBoardReaderError.self) { try resolve(observedSide: nil) }
    #expect(throws: JJVisualBoardReaderError.self) { try resolve(observedSide: "black", sourceStillOccupied: true) }
    #expect(throws: JJVisualBoardReaderError.self) { try resolve(observedSide: "black", otherUncertain: [source]) }
    var wronglyClassified = Array(classes)
    wronglyClassified[target] = "r"
    #expect(throws: JJVisualBoardReaderError.self) { try resolve(rawClasses: String(wronglyClassified), observedSide: "black") }
    wronglyClassified[target] = "."
    #expect(throws: JJVisualBoardReaderError.self) { try resolve(rawClasses: String(wronglyClassified), observedSide: "black") }
}

@Test func freshCaptureRecheckRequiresAnExactFingerprintAndAgreementOnAllOtherSquares() throws {
    let target = 9 * 9 + 6
    var expected = "..rakaer............cC...c.p.p.C...p..e..R.....PH.....P...P...P...............p...REAKAE..".map { $0 == "." ? nil : String($0) }
    expected[8 * 9 + 6] = nil
    expected[target] = "p"
    var partial = expected
    partial[target] = nil
    let classes = expected.map { $0 ?? "." }.joined()
    func verify(board: [String?] = partial, fingerprintMatches: Bool = true,
                uncertain: [Int] = [target], observedSide: String? = "black", rawClasses: String = classes) -> [String?]? {
        JJVisualBoardReader.reconcileFreshCaptureSample(
            recognizedBoard: board, expectedBoard: expected, uncertainSquares: uncertain,
            classes: rawClasses, target: target, fingerprintMatches: fingerprintMatches, observedSide: observedSide
        )
    }
    #expect(verify() == expected)
    #expect(verify(fingerprintMatches: false) == nil)
    #expect(verify(uncertain: [target, 4]) == nil)
    #expect(verify(observedSide: "red") == nil)
    #expect(verify(observedSide: nil) == nil)
    var otherMove = partial
    otherMove[13] = "R"
    #expect(verify(board: otherMove) == nil)
    var staleGlyph = Array(classes)
    staleGlyph[target] = "B"
    #expect(verify(rawClasses: String(staleGlyph)) == nil)
}


@Test func threeMatchingButIllegalFramesCannotAdvanceTheConfirmedBoard() throws {
    let initial = visualTestStandardBoard()
    var observed = initial
    let reader = JJVisualBoardReader(stabilityFrames: 2, enablePieceRecognition: true,
                                     recognitionOverride: { _ in observed })
    let snapshot = try #require(try reader.ingest(visualTestFrame(board: initial), observedAt: 1))
    observed[54] = nil
    observed[36] = "P" // a pawn cannot jump two squares
    let illegalFrame = try visualTestFrame(board: observed)
    var refused = false
    var emitted: BridgeSnapshot?
    for tick in 2...20 {
        do { if let result = try reader.ingest(illegalFrame, observedAt: UInt64(tick)) { emitted = result } }
        catch { refused = refused || error.localizedDescription.contains("illegal_single_step") }
    }
    #expect(refused)
    #expect(emitted == nil)
    #expect(reader.positionDiagnostic().contains(snapshot.boardHash))
    observed = initial
    observed[54] = nil
    observed[45] = "P"
    let legalFrame = try visualTestFrame(board: observed)
    for tick in 21...40 {
        if let result = try reader.ingest(legalFrame, observedAt: UInt64(tick)) { emitted = result; break }
    }
    #expect(emitted?.board == observed)
    #expect(emitted?.sideToMove == "black")
}


@Test func verifiedBoardIsRepublishedAfterACompletelyObscuredBatchClears() throws {
    let board = visualTestStandardBoard()
    var obscured = false
    let reader = JJVisualBoardReader(stabilityFrames: 2, enablePieceRecognition: true, recognitionOverride: { _ in
        if obscured { throw JJVisualBoardReaderError.lowConfidenceDiagnostic("test modal obscures the pieces") }
        return board
    })
    let cleanFrame = try visualTestFrame(board: board)
    let changed = try visualTestFrame(board: board, highlightSquares: [21, 22, 23, 30, 31, 32, 39, 40, 41])
    let initial = try #require(try reader.ingest(cleanFrame, observedAt: 1))
    obscured = true
    var refused = false
    var t: UInt64 = 2
    for _ in 0..<18 {
        do { #expect(try reader.ingest(changed, observedAt: t) == nil) }
        catch { refused = error.localizedDescription.contains("recognitionConsensus=failed"); break }
        t += 1
    }
    #expect(refused)
    obscured = false
    var emitted: [BridgeSnapshot] = []
    for _ in 0..<15 {
        t += 1
        if let snapshot = try reader.ingest(cleanFrame, observedAt: t) { emitted.append(snapshot) }
    }
    #expect(emitted.count == 1)
    #expect(emitted.first?.gameID == initial.gameID)
    #expect(emitted.first?.boardHash == initial.boardHash)
    #expect((emitted.first?.observedAt ?? 0) > initial.observedAt)
}
