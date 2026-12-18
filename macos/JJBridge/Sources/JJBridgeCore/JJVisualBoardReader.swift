import CoreGraphics
import Foundation
import ImageIO

public struct JJVisualFrame {
    public let width: Int
    public let height: Int
    public let bytesPerRow: Int
    private let pixels: [UInt8]
    private let borrowedPixels: UnsafePointer<UInt8>?

    public init(width: Int, height: Int, bytesPerRow: Int, pixels: [UInt8]) throws {
        guard width > 0, height > 0, bytesPerRow >= width * 4,
              pixels.count >= bytesPerRow * height else {
            throw JJVisualBoardReaderError.invalidFrame
        }
        self.width = width
        self.height = height
        self.bytesPerRow = bytesPerRow
        self.pixels = pixels
        self.borrowedPixels = nil
    }

    init(
        width: Int,
        height: Int,
        bytesPerRow: Int,
        borrowedPixels: UnsafePointer<UInt8>
    ) throws {
        guard width > 0, height > 0, bytesPerRow >= width * 4 else {
            throw JJVisualBoardReaderError.invalidFrame
        }
        self.width = width
        self.height = height
        self.bytesPerRow = bytesPerRow
        self.pixels = []
        self.borrowedPixels = borrowedPixels
    }

    public init(cgImage: CGImage) throws {
        let bytesPerRow = cgImage.width * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * cgImage.height)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue
            | CGImageAlphaInfo.premultipliedFirst.rawValue
        let success = pixels.withUnsafeMutableBytes { rawBuffer in
            guard let context = CGContext(
                data: rawBuffer.baseAddress,
                width: cgImage.width,
                height: cgImage.height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else {
                return false
            }
            context.draw(
                cgImage,
                in: CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height)
            )
            return true
        }
        guard success else { throw JJVisualBoardReaderError.invalidFrame }
        try self.init(
            width: cgImage.width,
            height: cgImage.height,
            bytesPerRow: bytesPerRow,
            pixels: pixels
        )
    }

    public static func load(contentsOf path: String) throws -> JJVisualFrame {
        let url = URL(fileURLWithPath: path) as CFURL
        guard let source = CGImageSourceCreateWithURL(url, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw JJVisualBoardReaderError.invalidFrame
        }
        return try JJVisualFrame(cgImage: image)
    }

    @inline(__always)
    func rgb(x: Int, y: Int) -> (Double, Double, Double) {
        let index = y * bytesPerRow + x * 4
        if let borrowedPixels {
            return (
                Double(borrowedPixels[index + 2]),
                Double(borrowedPixels[index + 1]),
                Double(borrowedPixels[index])
            )
        }
        return (
            Double(pixels[index + 2]),
            Double(pixels[index + 1]),
            Double(pixels[index])
        )
    }

    func copyBGRAData() -> Data {
        let byteCount = bytesPerRow * height
        if let borrowedPixels {
            return Data(bytes: borrowedPixels, count: byteCount)
        }
        return Data(pixels.prefix(byteCount))
    }

    @inline(__always)
    func rgbBilinear(x: Double, y: Double) -> (Double, Double, Double) {
        let clampedX = min(max(x, 0), Double(width - 1))
        let clampedY = min(max(y, 0), Double(height - 1))
        let x0 = Int(floor(clampedX))
        let y0 = Int(floor(clampedY))
        let x1 = min(x0 + 1, width - 1)
        let y1 = min(y0 + 1, height - 1)
        let fx = clampedX - Double(x0)
        let fy = clampedY - Double(y0)
        let a = rgb(x: x0, y: y0)
        let b = rgb(x: x1, y: y0)
        let c = rgb(x: x0, y: y1)
        let d = rgb(x: x1, y: y1)
        return (
            (a.0 * (1 - fx) + b.0 * fx) * (1 - fy) + (c.0 * (1 - fx) + d.0 * fx) * fy,
            (a.1 * (1 - fx) + b.1 * fx) * (1 - fy) + (c.1 * (1 - fx) + d.1 * fx) * fy,
            (a.2 * (1 - fx) + b.2 * fx) * (1 - fy) + (c.2 * (1 - fx) + d.2 * fx) * fy
        )
    }
}

public enum JJVisualBoardReaderError: Error, Equatable, LocalizedError {
    case invalidFrame
    case boardNotCalibrated
    case standardBoardNotFound
    case unsupportedBoardOrientation
    case lowConfidence
    case lowConfidenceDiagnostic(String)
    case emptyFrame

    public var errorDescription: String? {
        switch self {
        case .invalidFrame: "视觉输入帧无效"
        case .boardNotCalibrated: "JJ 棋盘视觉标定尚未完成"
        case .standardBoardNotFound: "未找到完整的 JJ 中国象棋标准开局棋盘，请新开或重来一局后停在标准开局"
        case .unsupportedBoardOrientation: "当前 JJ 棋盘方向暂不受支持"
        case .lowConfidence: "棋子视觉识别置信度不足"
        case .lowConfidenceDiagnostic(let detail): "棋子视觉识别置信度不足：\(detail)"
        case .emptyFrame: "视觉输入没有可用画面"
        }
    }
}

private struct JJVisualCalibration: Sendable {
    let xLines: [Double]
    let yLines: [Double]
    let xStep: Double
    let yStep: Double
    let mirrored: Bool
    let resetToStandardBoard: Bool
}

public struct JJVisualBoardGeometry: Sendable, Equatable {
    public let normalizedXLines: [Double]
    public let normalizedYLines: [Double]
    public let mirrored: Bool

    /// JJ keeps the human player's pieces at the bottom of the board. If the
    /// red pieces are rendered at the top, the human is therefore playing
    /// black and the Chess board must be rotated 180 degrees.
    public var inferredJJUserSide: String {
        mirrored ? "black" : "red"
    }

    public var normalizedBounds: CGRect {
        CGRect(
            x: normalizedXLines[0],
            y: normalizedYLines[0],
            width: normalizedXLines[8] - normalizedXLines[0],
            height: normalizedYLines[9] - normalizedYLines[0]
        )
    }

    public func point(iccs: String, canvasWidth: Double, canvasHeight: Double) throws -> CGPoint {
        let characters = Array(iccs)
        guard characters.count == 2,
              characters[0] >= "a", characters[0] <= "i",
              characters[1] >= "0", characters[1] <= "9" else {
            throw JJVisualBoardReaderError.invalidFrame
        }
        let file = Int(characters[0].asciiValue! - Character("a").asciiValue!)
        let rank = Int(characters[1].asciiValue! - Character("0").asciiValue!)
        let displayFile = mirrored ? 8 - file : file
        let displayRank = mirrored ? 9 - rank : rank
        return CGPoint(
            x: normalizedXLines[displayFile] * canvasWidth,
            y: normalizedYLines[displayRank] * canvasHeight
        )
    }

    public func mouseCalibration(inWindowFrame windowFrame: CGRect) throws -> JJBoardCalibration {
        return try JJBoardCalibration(
            xIntersections: normalizedXLines.map { windowFrame.minX + CGFloat($0) * windowFrame.width },
            yIntersections: normalizedYLines.map { windowFrame.minY + CGFloat($0) * windowFrame.height },
            orientation: mirrored ? .rotated180 : .redAtBottom
        )
    }
}

public final class JJVisualBoardReader: @unchecked Sendable {
    private struct ExpectedMove {
        let source: Int
        let target: Int
        let expectedAfterHash: String
    }

    private struct InferredChange {
        let board: [String?]
        let intermediateBoard: [String?]?
        let moveCount: Int

        init(board: [String?]) {
            self.board = board
            self.intermediateBoard = nil
            self.moveCount = 1
        }

        init(board: [String?], intermediateBoard: [String?], moveCount: Int) {
            self.board = board
            self.intermediateBoard = intermediateBoard
            self.moveCount = moveCount
        }
    }

    private let stabilityFrames: Int
    private let enablePieceRecognition: Bool
    private let recognitionOverride: ((JJVisualFrame) throws -> [String?])?
    // A non-consecutive 2-of-5 vote can accept flicker (A,B,A). Require
    // three adjacent, independently inferred full-board matches instead.
    private let recognitionSamplesRequired = 3
    private let recognitionMaximumAttempts = 7
    private let recognitionSampleInterval: UInt64 = 2
    private var ingestSequence: UInt64 = 0
    private var lastRecognitionSampleSequence: UInt64?
    private var recognitionAttemptCount = 0
    private var recognitionBoards: [[String?]] = []
    private var recognitionDiagnostics: [String] = []
    private var lastPieceDiagnostics: [String] = []
    private var calibration: JJVisualCalibration?
    private var currentBoard: [String?]?
    private var currentSide = "red"
    private var currentSignature: UInt64?
    private var currentSquareSignatures: [UInt64]?
    private var lastConfirmedCaptureTarget: Int?
    private var standardSignature: UInt64?
    private var candidateSignature: UInt64?
    private var candidateSquareSignatures: [UInt64]?
    private var candidateCount = 0
    private var lastCalibrationAttempt: UInt64?
    private var expectedMove: ExpectedMove?
    private var expectedMoveArmedAtSequence: UInt64?
    private var lastSnapshotBatch: [BridgeSnapshot] = []
    private var seededSnapshotPending = false
    private let gameID = UUID().uuidString
    // Only the live automatic-rematch session enables this. Probes and
    // limited/read-only sessions retain their existing behavior.
    var openingResetEnabled = false
    private(set) var openingResetDetected = false
    private var openingResetSamples = 0
    private var openingResetBoard: [String?]?
    private var openingResetOrientation: Bool?
    // Keep the last confirmed side even when a window resize discards geometry.
    private var confirmedBoardOrientation: Bool?

    public init(stabilityFrames: Int = 2, enablePieceRecognition: Bool = true) {
        self.stabilityFrames = max(1, stabilityFrames)
        self.enablePieceRecognition = enablePieceRecognition
        self.recognitionOverride = nil
    }

    public init(
        stabilityFrames: Int = 2,
        enablePieceRecognition: Bool = true,
        initialBoard: [String?],
        initialSideToMove: String
    ) throws {
        guard initialBoard.count == 90,
              initialSideToMove == "red" || initialSideToMove == "black" else {
            throw JJVisualBoardReaderError.invalidFrame
        }
        try Self.validateRecognizedBoard(initialBoard)
        self.stabilityFrames = max(1, stabilityFrames)
        self.enablePieceRecognition = enablePieceRecognition
        self.recognitionOverride = nil
        self.currentBoard = initialBoard
        self.currentSide = initialSideToMove
        self.seededSnapshotPending = true
    }

    init(
        stabilityFrames: Int = 2,
        enablePieceRecognition: Bool,
        recognitionOverride: ((JJVisualFrame) throws -> [String?])?
    ) {
        self.stabilityFrames = max(1, stabilityFrames)
        self.enablePieceRecognition = enablePieceRecognition
        self.recognitionOverride = recognitionOverride
    }

    init(
        stabilityFrames: Int = 2,
        initialBoard: [String?],
        initialSideToMove: String,
        recognitionOverride: ((JJVisualFrame) throws -> [String?])?
    ) throws {
        guard initialBoard.count == 90,
              initialSideToMove == "red" || initialSideToMove == "black" else {
            throw JJVisualBoardReaderError.invalidFrame
        }
        try Self.validateRecognizedBoard(initialBoard)
        self.stabilityFrames = max(1, stabilityFrames)
        self.enablePieceRecognition = true
        self.recognitionOverride = recognitionOverride
        self.currentBoard = initialBoard
        self.currentSide = initialSideToMove
        self.seededSnapshotPending = true
    }

    public func reset() {
        rereadRequested = false
        needsConfirmedReadAfterFailure = false
        openingResetDetected = false
        openingResetSamples = 0
        openingResetBoard = nil
        openingResetOrientation = nil
        confirmedBoardOrientation = nil
        calibration = nil
        currentBoard = nil
        currentSide = "red"
        currentSignature = nil
        currentSquareSignatures = nil
        lastConfirmedCaptureTarget = nil
        standardSignature = nil
        candidateSignature = nil
        candidateSquareSignatures = nil
        candidateCount = 0
        resetRecognitionSampling()
        ingestSequence = 0
        lastCalibrationAttempt = nil
        expectedMove = nil
        expectedMoveArmedAtSequence = nil
        seededSnapshotPending = false
        lastPieceDiagnostics = []
    }

    public func prepareForRecalibration() {
        openingResetSamples = 0
        openingResetOrientation = nil
        calibration = nil
        currentSignature = nil
        currentSquareSignatures = nil
        lastConfirmedCaptureTarget = nil
        candidateSignature = nil
        candidateSquareSignatures = nil
        candidateCount = 0
        resetRecognitionSampling()
        lastCalibrationAttempt = nil
        lastPieceDiagnostics = []
    }

    public func expectMove(
        fromICCS from: String,
        toICCS to: String,
        expectedAfterHash: String
    ) throws {
        guard !openingResetDetected, let board = currentBoard else {
            throw JJVisualBoardReaderError.lowConfidenceDiagnostic("尚无已确认棋盘，无法登记预期着法 \(from)-\(to)")
        }
        guard let source = Self.square(from), let target = Self.square(to), source != target else {
            throw JJVisualBoardReaderError.lowConfidenceDiagnostic("预期坐标无效：\(from)-\(to)")
        }
        guard let movingPiece = board[source], Self.side(of: movingPiece) == currentSide else {
            throw JJVisualBoardReaderError.lowConfidenceDiagnostic(
                "预期起点 \(from) 与当前棋盘不符：piece=\(board[source] ?? "empty") sideToMove=\(currentSide)"
            )
        }
        var expectedBoard = board
        expectedBoard[source] = nil
        expectedBoard[target] = movingPiece
        let expectedSide = currentSide == "red" ? "black" : "red"
        guard Self.positionHash(board: expectedBoard, side: expectedSide) == expectedAfterHash else {
            throw JJVisualBoardReaderError.lowConfidenceDiagnostic(
                "预期着法摘要不一致：\(from)-\(to)，当前行棋方=\(currentSide)"
            )
        }
        expectedMove = ExpectedMove(
            source: source,
            target: target,
            expectedAfterHash: expectedAfterHash
        )
        expectedMoveArmedAtSequence = ingestSequence
        candidateSignature = nil
        candidateSquareSignatures = nil
        candidateCount = 0
        resetRecognitionSampling()
    }

    private var rereadRequested = false
    private var needsConfirmedReadAfterFailure = false

    func requestCurrentGameRead(gameID: String) {
        guard self.gameID == gameID, currentBoard != nil, expectedMove == nil, !openingResetDetected else { return }
        // Force fresh sampling, but keep the last confirmed per-square baseline
        // to distinguish one changed square from unrelated unchanged pieces.
        currentSignature = nil
        candidateSignature = nil
        candidateSquareSignatures = nil
        candidateCount = 0
        resetRecognitionSampling()
        rereadRequested = true
    }

    public func cancelExpectedMove() {
        expectedMove = nil
        expectedMoveArmedAtSequence = nil
        resetRecognitionSampling()
    }

    /// Returns the ordered, fully verified positions represented by the most
    /// recent ingest. A fast AI move followed by one legal opponent reply
    /// yields the derived intermediate AI board and then the observed board.
    public func takeLastSnapshotBatch() -> [BridgeSnapshot] {
        defer { lastSnapshotBatch.removeAll(keepingCapacity: true) }
        return lastSnapshotBatch
    }

    public func geometry() -> JJVisualBoardGeometry? {
        guard let calibration else { return nil }
        return JJVisualBoardGeometry(
            normalizedXLines: calibration.xLines,
            normalizedYLines: calibration.yLines,
            mirrored: calibration.mirrored
        )
    }

    public func pieceRecognitionDiagnostics() -> [String] {
        lastPieceDiagnostics
    }

    public func expectedMoveDiagnostic() -> String? {
        guard let expectedMove, let currentBoard else { return nil }
        let sourcePiece = currentBoard[expectedMove.source] ?? "empty"
        return "move=\(Self.coordinate(expectedMove.source))-\(Self.coordinate(expectedMove.target)) sourcePiece=\(sourcePiece) sideToMove=\(currentSide) expectedAfterHash=\(expectedMove.expectedAfterHash)"
    }

    public func ingestDiagnostic() -> String {
        "ingestSequence=\(ingestSequence) candidateCount=\(candidateCount) recognitionAttempts=\(recognitionAttemptCount) recognitionSamples=\(recognitionBoards.count) signatureCandidate=\(candidateSignature != nil)"
    }

    public func positionDiagnostic() -> String {
        guard let currentBoard else { return "sideToMove=unknown boardHash=unavailable" }
        return "sideToMove=\(currentSide) boardHash=\(Self.positionHash(board: currentBoard, side: currentSide))"
    }

    public func verifyCurrentPosition(
        _ frame: JJVisualFrame,
        expected: BridgeSnapshot
    ) throws -> BridgeSnapshot {
        guard !openingResetDetected, let currentBoard, let calibration,
              expected.gameID == gameID,
              expected.board == currentBoard,
              expected.sideToMove == currentSide,
              expected.boardHash == Self.positionHash(board: currentBoard, side: currentSide) else {
            throw JJVisualBoardReaderError.lowConfidenceDiagnostic(
                "preflight=failed reason=reader_snapshot_mismatch"
            )
        }
        let captureReference = lastConfirmedCaptureTarget.flatMap { target -> CaptureReference? in
            guard let fingerprint = currentSquareSignatures?[target] else { return nil }
            return CaptureReference(board: currentBoard, target: target, fingerprint: fingerprint)
        }
        let recognized = try recognitionOverride?(frame) ?? recognize(frame, calibration: calibration,
                                                                     captureReference: captureReference)
        guard recognized == currentBoard else {
            throw JJVisualBoardReaderError.lowConfidenceDiagnostic(
                "preflight=failed reason=live_board_changed differences=\(Self.boardDifference(currentBoard, recognized))"
            )
        }
        try Self.validateRecognizedBoard(recognized)
        return try snapshot(board: recognized, side: currentSide, observedAt: Self.monotonicMilliseconds())
    }

    public func ingest(_ frame: JJVisualFrame, observedAt: UInt64? = nil) throws -> BridgeSnapshot? {
        lastSnapshotBatch.removeAll(keepingCapacity: true)
        ingestSequence &+= 1
        let observedAt = observedAt ?? Self.monotonicMilliseconds()
        // The old game must never publish a new opening under its old ID.
        guard !openingResetDetected else { return nil }
        if calibration == nil {
            if let lastCalibrationAttempt, observedAt - lastCalibrationAttempt < 500 {
                return nil
            }
            lastCalibrationAttempt = observedAt
            var keepOpeningSamples = false
            defer {
                if !keepOpeningSamples {
                    openingResetSamples = 0
                    openingResetOrientation = nil
                }
            }
            let previousBoard = currentBoard
            let previousSide = currentSide
            let calibrated = try calibrate(frame, expectedBoard: previousBoard)
            var calibratedBoard: [String?]?
            if enablePieceRecognition {
                let expectedCalibrationBoard = calibrated.resetToStandardBoard
                    ? Self.standardBoard()
                    : previousBoard
                let recognizedBoard = try recognitionOverride?(frame)
                    ?? recognize(frame, calibration: calibrated)
                try Self.validateRecognizedBoard(recognizedBoard)
                if observeOpeningReset(board: recognizedBoard, mirrored: calibrated.mirrored,
                                       previousOrientation: confirmedBoardOrientation) {
                    keepOpeningSamples = true
                    return nil
                }
                if let expectedCalibrationBoard, recognizedBoard != expectedCalibrationBoard {
                    guard previousBoard != nil,
                          try inferSingleRecognizedMove(
                              previousBoard: previousBoard,
                              recognizedBoard: recognizedBoard
                          ) != nil else {
                        throw JJVisualBoardReaderError.lowConfidenceDiagnostic(
                            "calibrationBoardCrossCheck=failed differences=\(Self.boardDifference(expectedCalibrationBoard, recognizedBoard))"
                        )
                    }
                }
                calibratedBoard = recognizedBoard
            }
            calibration = calibrated
            confirmedBoardOrientation = calibrated.mirrored
            let squareSignatures = Self.squareSignatures(frame, calibration: calibrated)
            currentSignature = Self.combinedSignature(squareSignatures)
            currentSquareSignatures = squareSignatures
            if calibrated.resetToStandardBoard {
                standardSignature = currentSignature
            }
            if previousBoard != nil {
                if calibrated.resetToStandardBoard
                    && (!enablePieceRecognition || calibratedBoard == Self.standardBoard()) {
                    let wasAlreadyStandard = previousBoard == Self.standardBoard()
                        && previousSide == "red"
                    currentBoard = Self.standardBoard()
                    currentSide = "red"
                    expectedMove = nil
                    if !wasAlreadyStandard {
                        // The old midgame seed has been superseded by a
                        // visually confirmed new standard game. Do not let
                        // seededSnapshotPending reinterpret the reset as a
                        // move from the previous game on the next frame.
                        seededSnapshotPending = false
                        let resetSnapshot = try snapshot(board: currentBoard!, side: currentSide, observedAt: observedAt)
                        lastSnapshotBatch.append(resetSnapshot)
                        return resetSnapshot
                    }
                }
                if seededSnapshotPending {
                    seededSnapshotPending = false
                    if let calibratedBoard, calibratedBoard != previousBoard {
                        let inferred = try inferSingleRecognizedMove(
                            previousBoard: previousBoard,
                            recognizedBoard: calibratedBoard
                        )
                        if let inferred {
                            if inferred.moveCount % 2 == 1 {
                                currentSide = previousSide == "red" ? "black" : "red"
                            }
                            if let intermediateBoard = inferred.intermediateBoard {
                                let intermediateSide = currentSide == "red" ? "black" : "red"
                                lastSnapshotBatch.append(try snapshot(
                                    board: intermediateBoard,
                                    side: intermediateSide,
                                    observedAt: observedAt
                                ))
                            }
                        }
                        currentBoard = calibratedBoard
                        expectedMove = nil
                    }
                    let seededSnapshot = try snapshot(board: currentBoard!, side: currentSide, observedAt: observedAt)
                    lastSnapshotBatch.append(seededSnapshot)
                    return seededSnapshot
                }
                if let calibratedBoard, calibratedBoard != previousBoard {
                    let inferred = try inferSingleRecognizedMove(
                        previousBoard: previousBoard,
                        recognizedBoard: calibratedBoard
                    )
                    if let inferred {
                        if inferred.moveCount % 2 == 1 {
                            currentSide = previousSide == "red" ? "black" : "red"
                        }
                        if let intermediateBoard = inferred.intermediateBoard {
                            let intermediateSide = currentSide == "red" ? "black" : "red"
                            lastSnapshotBatch.append(try snapshot(
                                board: intermediateBoard,
                                side: intermediateSide,
                                observedAt: observedAt
                            ))
                        }
                    }
                    currentBoard = calibratedBoard
                    expectedMove = nil
                    let recalibratedSnapshot = try snapshot(board: currentBoard!, side: currentSide, observedAt: observedAt)
                    lastSnapshotBatch.append(recalibratedSnapshot)
                    return recalibratedSnapshot
                }
                return nil
            }
            if calibrated.resetToStandardBoard {
                currentBoard = Self.standardBoard()
                currentSide = "red"
            } else if let calibratedBoard {
                currentBoard = calibratedBoard
                currentSide = "red"
            } else {
                throw JJVisualBoardReaderError.standardBoardNotFound
            }
            return try snapshot(board: currentBoard!, side: currentSide, observedAt: observedAt)
        }

        let squareSignatures = Self.squareSignatures(frame, calibration: calibration!)
        let signature = Self.combinedSignature(squareSignatures)
        // In visual-recognition mode, pixel signatures only announce that the
        // board area may have changed; they must not decide whether a move is
        // ever recognized. Selection rings, last-move markers and animated
        // hints can keep changing those signatures after the AI command has
        // already been confirmed. Start full-board Paddi sampling after the
        // short frame-count debounce, keep sampling across signature changes,
        // and require three adjacent matching 90-square classifications.
        if enablePieceRecognition {
            let recognitionPending = candidateSignature != nil
                || needsConfirmedReadAfterFailure
                || recognitionAttemptCount > 0
                || !recognitionBoards.isEmpty
            guard signature != currentSignature || recognitionPending else {
                return nil
            }
            if candidateSignature == nil {
                candidateCount = 1
            } else {
                candidateCount += 1
            }
            candidateSignature = signature
            candidateSquareSignatures = squareSignatures
            guard candidateCount >= stabilityFrames else { return nil }
            return try ingestRecognizedChangeFrame(
                frame,
                signature: signature,
                squareSignatures: squareSignatures,
                observedAt: observedAt
            )
        }
        if signature == currentSignature {
            candidateSignature = nil
            candidateSquareSignatures = nil
            candidateCount = 0
            resetRecognitionSampling()
            return nil
        }
        if candidateSignature == signature {
            candidateCount += 1
        } else {
            candidateSignature = signature
            candidateSquareSignatures = squareSignatures
            candidateCount = 1
            resetRecognitionSampling()
        }
        guard candidateCount >= stabilityFrames, let candidateSquareSignatures else {
            return nil
        }
        if !enablePieceRecognition,
           let standardSignature,
           signature == standardSignature,
           currentBoard != Self.standardBoard() {
            currentBoard = Self.standardBoard()
            currentSide = "red"
            currentSignature = signature
            currentSquareSignatures = candidateSquareSignatures
            candidateSignature = nil
            self.candidateSquareSignatures = nil
            candidateCount = 0
            resetRecognitionSampling()
            return try snapshot(board: currentBoard!, side: currentSide, observedAt: observedAt)
        }

        var inferredChange: InferredChange?
        if !enablePieceRecognition {
            inferredChange = try recognizeChanges(
                frame,
                calibration: calibration!,
                previousBoard: currentBoard,
                previousSignatures: currentSquareSignatures,
                currentSignatures: candidateSquareSignatures
            )
        }
        var consensusBoard: [String?]?
        if enablePieceRecognition {
            // JJVisualFrame may borrow a locked CVPixelBuffer. Each sample is
            // therefore classified synchronously inside this ingest call;
            // only board strings/diagnostics survive into the next callback.
            if let lastRecognitionSampleSequence,
               ingestSequence - lastRecognitionSampleSequence < recognitionSampleInterval {
                return nil
            }
            lastRecognitionSampleSequence = ingestSequence
            recognitionAttemptCount += 1
            do {
                let sampledBoard = try recognitionOverride?(frame)
                    ?? recognize(frame, calibration: calibration!)
                try Self.validateRecognizedBoard(sampledBoard)
                recognitionBoards.append(sampledBoard)
                let differences = currentBoard.map {
                    Self.boardDifference($0, sampledBoard)
                } ?? "unknown"
                recognitionDiagnostics.append(
                    "sample=\(recognitionAttemptCount) changed=\(differences)"
                )
                if ProcessInfo.processInfo.environment["JJ_VISUAL_DEBUG"] == "1" {
                    let hash = Self.positionHash(board: sampledBoard, side: currentSide)
                    fputs(
                        "JJ_VISUAL_SAMPLE attempt=\(recognitionAttemptCount) sideToMove=\(currentSide) pieces=\(sampledBoard.compactMap { $0 }.count) hash=\(hash) changed=\(differences)\n",
                        stderr
                    )
                }
            } catch let error as JJVisualBoardReaderError {
                let detail: String?
                switch error {
                case .lowConfidenceDiagnostic(let message): detail = message
                case .lowConfidence: detail = "vision_feature_print_unavailable"
                default: detail = nil
                }
                if let detail {
                    recognitionDiagnostics.append(detail)
                    if ProcessInfo.processInfo.environment["JJ_VISUAL_DEBUG"] == "1" {
                        fputs(
                            "JJ_VISUAL_SAMPLE_REJECT attempt=\(recognitionAttemptCount) reason=\(detail)\n",
                            stderr
                        )
                    }
                    // A rejected inference breaks temporal adjacency. Do not
                    // let matching boards on either side of a bad frame vote
                    // together as if they were consecutive.
                    recognitionBoards.removeAll(keepingCapacity: true)
                    if recognitionAttemptCount < recognitionMaximumAttempts {
                        return nil
                    }
                    throw failRecognitionConsensus(reason: "sample_limit_reached")
                }
                throw error
            }
            if recognitionBoards.count >= recognitionSamplesRequired {
                let suffix = recognitionBoards.suffix(recognitionSamplesRequired)
                if let first = suffix.first, suffix.allSatisfy({ $0 == first }) {
                    consensusBoard = first
                }
            }
            guard consensusBoard != nil else {
                if recognitionAttemptCount < recognitionMaximumAttempts { return nil }
                throw failRecognitionConsensus(reason: "insufficient_agreement")
            }
        }

        let recognized: [String?]
        if enablePieceRecognition {
            guard let sampledBoard = consensusBoard else { throw failRecognitionConsensus(reason: "consensus_board_missing") }
            inferredChange = try inferSingleRecognizedMove(
                previousBoard: currentBoard,
                recognizedBoard: sampledBoard
            )
            recognized = sampledBoard
            try Self.validateRecognizedBoard(recognized)
        } else if let inferredChange {
            recognized = inferredChange.board
        } else {
            currentSignature = signature
            currentSquareSignatures = candidateSquareSignatures
            candidateSignature = nil
            self.candidateSquareSignatures = nil
            candidateCount = 0
            resetRecognitionSampling()
            return nil
        }
        if currentBoard == recognized {
            currentSignature = signature
            currentSquareSignatures = candidateSquareSignatures
            candidateSignature = nil
            self.candidateSquareSignatures = nil
            candidateCount = 0
            resetRecognitionSampling()
            return nil
        }
        if let inferredChange {
            if inferredChange.moveCount % 2 == 1 {
                currentSide = currentSide == "red" ? "black" : "red"
            }
            if let intermediateBoard = inferredChange.intermediateBoard {
                let intermediateSide = currentSide == "red" ? "black" : "red"
                lastSnapshotBatch.append(try snapshot(
                    board: intermediateBoard,
                    side: intermediateSide,
                    observedAt: observedAt
                ))
            }
        }
        if expectedMove != nil { expectedMove = nil }
        currentBoard = recognized
        currentSignature = signature
        currentSquareSignatures = candidateSquareSignatures
        candidateSignature = nil
        self.candidateSquareSignatures = nil
        candidateCount = 0
        resetRecognitionSampling()
        let finalSnapshot = try snapshot(board: recognized, side: currentSide, observedAt: observedAt)
        lastSnapshotBatch.append(finalSnapshot)
        return finalSnapshot
    }

    private func ingestRecognizedChangeFrame(
        _ frame: JJVisualFrame,
        signature: UInt64,
        squareSignatures: [UInt64],
        observedAt: UInt64
    ) throws -> BridgeSnapshot? {
        if let expectedMoveArmedAtSequence,
           ingestSequence - expectedMoveArmedAtSequence < UInt64(stabilityFrames) {
            return nil
        }
        if let lastRecognitionSampleSequence,
           ingestSequence - lastRecognitionSampleSequence < recognitionSampleInterval {
            return nil
        }
        lastRecognitionSampleSequence = ingestSequence
        recognitionAttemptCount += 1

        // Opening occupancy is symmetric under rotation. Re-read its current
        // orientation before full Paddi recognition, not the old game's side.
        // A timeout can end a round at zero plies, so an unchanged logical
        // starting board is still eligible if it now faces the other way.
        if openingResetEnabled, let currentBoard, let old = calibration {
            let standard = Self.standardBoard()
            let requiresSideChange = currentBoard == standard
            let xs = old.xLines.map { $0 * Double(frame.width) }
            let ys = old.yLines.map { $0 * Double(frame.height) }
            let dx = old.xStep * Double(frame.width)
            let dy = old.yStep * Double(frame.height)
            func confirmsOpening(_ grid: JJVisualCalibration) -> Bool {
                guard let board = try? (recognitionOverride?(frame) ?? recognize(frame, calibration: grid)) else {
                    return false
                }
                return observeOpeningReset(board: board, mirrored: grid.mirrored, previousOrientation: old.mirrored)
            }
            var foundOpening = false
            let top = Self.backRankRedFraction(frame: frame, xLines: xs, y: ys[0], xStep: dx, yStep: dy)
            let bottom = Self.backRankRedFraction(frame: frame, xLines: xs, y: ys[9], xStep: dx, yStep: dy)
            let mirrored = top > bottom + 0.15
            if (!requiresSideChange || mirrored != old.mirrored),
               Self.matchesOccupancy(frame: frame, board: standard,
                                     xLines: xs, yLines: ys, xStep: dx, yStep: dy, mirrored: mirrored) {
                foundOpening = confirmsOpening(JJVisualCalibration(xLines: old.xLines, yLines: old.yLines,
                    xStep: old.xStep, yStep: old.yStep, mirrored: mirrored, resetToStandardBoard: true))
            }
            // A tournament round can move the grid as well as swap sides.
            // Use fresh geometry after unsuccessful samples, and for each confirmation.
            if !foundOpening, recognitionAttemptCount >= recognitionMaximumAttempts || openingResetSamples > 0,
               let fresh = try? calibrate(frame, expectedBoard: standard),
               !requiresSideChange || fresh.mirrored != old.mirrored {
                foundOpening = confirmsOpening(fresh)
            }
            if foundOpening {
                // Keep ordinary move consensus separate from opening evidence.
                resetRecognitionSampling()
                lastRecognitionSampleSequence = ingestSequence
                return nil
            }
        }
        openingResetSamples = 0
        openingResetOrientation = nil

        let sampledBoard: [String?]
        do {
            let unchangedSquares: Set<Int>
            if let previousSignatures = currentSquareSignatures,
               previousSignatures.count == 90,
               squareSignatures.count == 90 {
                unchangedSquares = Set((0..<90).filter {
                    previousSignatures[$0] == squareSignatures[$0]
                })
            } else {
                unchangedSquares = []
            }
            sampledBoard = try recognitionOverride?(frame)
                ?? recognize(
                    frame,
                    calibration: calibration!,
                    previousBoard: currentBoard,
                    unchangedSquareIndices: unchangedSquares,
                    recoveringSide: expectedMove == nil ? currentSide : nil
                )
            try Self.validateRecognizedBoard(sampledBoard)
            recognitionBoards.append(sampledBoard)
            recognitionDiagnostics.append(
                "sample=\(recognitionAttemptCount) changed=\(Self.boardDifference(currentBoard ?? [], sampledBoard))"
            )
        } catch let error as JJVisualBoardReaderError {
            let detail: String?
            switch error {
            case .lowConfidenceDiagnostic(let message): detail = message
            case .lowConfidence: detail = "vision_feature_print_unavailable"
            default: detail = nil
            }
            guard let detail else { throw error }
            recognitionDiagnostics.append(detail)
            recognitionBoards.removeAll(keepingCapacity: true)
            if recognitionAttemptCount >= recognitionMaximumAttempts {
                throw failRecognitionConsensus(reason: "sample_limit_reached")
            }
            return nil
        }

        let consensusBoard: [String?]?
        if recognitionBoards.count >= recognitionSamplesRequired {
            let suffix = recognitionBoards.suffix(recognitionSamplesRequired)
            if let first = suffix.first, suffix.allSatisfy({ $0 == first }) {
                consensusBoard = first
            } else {
                consensusBoard = nil
            }
        } else {
            consensusBoard = nil
        }

        guard let recognized = consensusBoard else {
            if recognitionAttemptCount >= recognitionMaximumAttempts {
                throw failRecognitionConsensus(reason: "insufficient_agreement")
            }
            return nil
        }

        // A stable pre-move board is not an error while an AI command is
        // awaiting confirmation: its mouse event may still be in flight.
        // For ordinary JJ turns, however, this is a UI-only pixel change; use
        // the classified board as the new visual baseline so blinking markers
        // do not keep retriggering the expensive recognizer.
        if recognized == currentBoard {
            if expectedMove != nil {
                resetRecognitionSampling()
                lastRecognitionSampleSequence = ingestSequence
            } else {
                currentSignature = signature
                currentSquareSignatures = squareSignatures
                candidateSignature = nil
                candidateSquareSignatures = nil
                candidateCount = 0
                resetRecognitionSampling()
            }
            if rereadRequested || needsConfirmedReadAfterFailure {
                rereadRequested = false
                needsConfirmedReadAfterFailure = false
                return try snapshot(board: recognized, side: currentSide, observedAt: observedAt)
            }
            return nil
        }

        guard let previousBoard = currentBoard else { return nil }
        let inferred: InferredChange?
        do {
            inferred = try inferSingleRecognizedMove(previousBoard: previousBoard, recognizedBoard: recognized)
        } catch {
            invalidateRecognitionBatch()
            throw error
        }
        guard let inferredChange = inferred else { return nil }
        let captureTarget = inferredChange.moveCount == 1 ? previousBoard.indices.first {
            previousBoard[$0] != nil && recognized[$0] != nil && previousBoard[$0] != recognized[$0]
        } : nil
        if let captureTarget {
            lastConfirmedCaptureTarget = captureTarget
        } else if let last = lastConfirmedCaptureTarget,
                  previousBoard[last] != recognized[last] || currentSquareSignatures?[last] != squareSignatures[last] {
            lastConfirmedCaptureTarget = nil
        }
        if inferredChange.moveCount % 2 == 1 {
            currentSide = currentSide == "red" ? "black" : "red"
        }
        if let intermediateBoard = inferredChange.intermediateBoard {
            let intermediateSide = currentSide == "red" ? "black" : "red"
            lastSnapshotBatch.append(try snapshot(
                board: intermediateBoard,
                side: intermediateSide,
                observedAt: observedAt
            ))
        }

        rereadRequested = false
        needsConfirmedReadAfterFailure = false
        expectedMove = nil
        expectedMoveArmedAtSequence = nil
        currentBoard = recognized
        currentSignature = signature
        currentSquareSignatures = squareSignatures
        candidateSignature = nil
        candidateSquareSignatures = nil
        candidateCount = 0
        resetRecognitionSampling()
        let finalSnapshot = try snapshot(board: recognized, side: currentSide, observedAt: observedAt)
        lastSnapshotBatch.append(finalSnapshot)
        return finalSnapshot
    }

    /// Require three matching classifications of the opening or its legal first ply.
    /// A legal return to the initial position in the same orientation is not
    /// a new game (e.g. both sides move their horses out and back).
    @discardableResult
    private func observeOpeningReset(board: [String?], mirrored: Bool, previousOrientation: Bool?) -> Bool {
        guard openingResetEnabled, !seededSnapshotPending, let previous = currentBoard else { return false }
        let standard = Self.standardBoard()
        if previous == standard {
            // Same-facing opening samples and ordinary first moves prove
            // nothing about round identity when the previous board is blank.
            guard let previousOrientation, previousOrientation != mirrored else { return false }
        } else {
            guard previous != board else { return false }
        }
        guard board == standard || JJXiangqiRules.inferSingleMove(from: standard, to: board, side: "red") != nil else {
            return false
        }
        if previousOrientation == nil || previousOrientation == mirrored {
            if JJXiangqiRules.inferSingleMove(from: previous, to: board, side: currentSide) != nil { return false }
            if expectedMove != nil, (try? inferSingleRecognizedMove(previousBoard: previous, recognizedBoard: board)) != nil {
                return false
            }
        }
        if openingResetOrientation != mirrored || openingResetBoard != board { openingResetSamples = 0 }
        openingResetBoard = board
        openingResetOrientation = mirrored
        openingResetSamples += 1
        if openingResetSamples >= recognitionSamplesRequired { openingResetDetected = true }
        return true
    }

    /// The model's complete 90-square position is the source of truth. A turn
    /// advances only when exactly one source square becomes empty and exactly
    /// one destination square receives that same side-to-move piece. Captures
    /// are allowed; a frame that skipped an intervening reply is rejected.
    private func inferSingleRecognizedMove(
        previousBoard: [String?]?,
        recognizedBoard: [String?]
    ) throws -> InferredChange? {
        guard let previousBoard, previousBoard.count == 90, recognizedBoard.count == 90 else {
            throw JJVisualBoardReaderError.lowConfidenceDiagnostic("singleMove=failed reason=missing_previous_board")
        }
        let changed = (0..<90).filter { previousBoard[$0] != recognizedBoard[$0] }
        guard !changed.isEmpty else { return nil }

        if let expectedMove {
            let source = expectedMove.source
            let target = expectedMove.target
            guard let movingPiece = previousBoard[source],
                  Self.side(of: movingPiece) == currentSide,
                  source != target else {
                throw JJVisualBoardReaderError.lowConfidenceDiagnostic(
                    "singleMove=failed reason=expected_ai_move_mismatch expected=\(Self.coordinate(source))-\(Self.coordinate(target)) changedSquares=[\(changed.map(Self.coordinate).joined(separator: ","))] differences=\(Self.boardDifference(previousBoard, recognizedBoard))"
                )
            }
            var expectedBoard = previousBoard
            expectedBoard[source] = nil
            expectedBoard[target] = movingPiece
            let nextSide = currentSide == "red" ? "black" : "red"
            guard Self.positionHash(board: expectedBoard, side: nextSide) == expectedMove.expectedAfterHash else {
                throw JJVisualBoardReaderError.lowConfidenceDiagnostic(
                    "singleMove=failed reason=expected_hash_mismatch expected=\(Self.coordinate(source))-\(Self.coordinate(target))"
                )
            }
            if recognizedBoard == expectedBoard {
                return InferredChange(board: recognizedBoard)
            }

            // The JJ opponent can reply before the next stable visual sample.
            // Accept exactly one legal opponent reply after the registered AI
            // move, while retaining the intermediate AI board for ordered
            // protocol publication and acknowledgement.
            guard JJXiangqiRules.inferSingleMove(
                from: expectedBoard,
                to: recognizedBoard,
                side: nextSide
            ) != nil else {
                throw JJVisualBoardReaderError.lowConfidenceDiagnostic(
                    "singleMove=failed reason=expected_ai_plus_one_legal_reply_only expected=\(Self.coordinate(source))-\(Self.coordinate(target)) changedSquares=[\(changed.map(Self.coordinate).joined(separator: ","))] differences=\(Self.boardDifference(previousBoard, recognizedBoard))"
                )
            }
            return InferredChange(
                board: recognizedBoard,
                intermediateBoard: expectedBoard,
                moveCount: 2
            )
        }

        guard changed.count == 2 else {
            throw JJVisualBoardReaderError.lowConfidenceDiagnostic(
                "singleMove=failed reason=multiple_square_changes changedCount=\(changed.count) changedSquares=[\(changed.map(Self.coordinate).joined(separator: ","))] differences=\(Self.boardDifference(previousBoard, recognizedBoard))"
            )
        }
        let sources = changed.filter { previousBoard[$0] != nil && recognizedBoard[$0] == nil }
        let targets = changed.filter { recognizedBoard[$0] != nil && previousBoard[$0] != recognizedBoard[$0] }
        guard sources.count == 1, targets.count == 1,
              let source = sources.first, let target = targets.first,
              let movingPiece = previousBoard[source],
              recognizedBoard[target] == movingPiece,
              Self.side(of: movingPiece) == currentSide,
              previousBoard[target] == nil || Self.side(of: previousBoard[target]!) != currentSide else {
            throw JJVisualBoardReaderError.lowConfidenceDiagnostic(
                "singleMove=failed reason=not_one_piece_relocation changedSquares=[\(changed.map(Self.coordinate).joined(separator: ","))] expectedSide=\(currentSide) differences=\(Self.boardDifference(previousBoard, recognizedBoard))"
            )
        }
        // A legal-looking relocation can still be a two-square OCR error.
        // Never advance this reader's baseline before the same rules used by
        // the receiving game have accepted the move.
        guard JJXiangqiRules.inferSingleMove(from: previousBoard, to: recognizedBoard, side: currentSide) != nil else {
            throw JJVisualBoardReaderError.lowConfidenceDiagnostic(
                "singleMove=failed reason=illegal_single_step candidate=\(Self.coordinate(source))-\(Self.coordinate(target)) side=\(currentSide)"
            )
        }
        return InferredChange(board: recognizedBoard)
    }

    private func resetRecognitionSampling() {
        lastRecognitionSampleSequence = nil
        recognitionAttemptCount = 0
        recognitionBoards.removeAll(keepingCapacity: true)
        recognitionDiagnostics.removeAll(keepingCapacity: true)
    }

    private func failRecognitionConsensus(reason: String) -> JJVisualBoardReaderError {
        let boardSummaries = recognitionBoards.map { board in
            let pieces = board.enumerated().compactMap { index, piece in
                piece.map { "\(Self.coordinate(index)):\($0)" }
            }
            return pieces.joined(separator: ",")
        }
        let error = JJVisualBoardReaderError.lowConfidenceDiagnostic(
            "recognitionConsensus=failed reason=\(reason) attempts=\(recognitionAttemptCount)/\(recognitionMaximumAttempts) requiredAgreement=\(recognitionSamplesRequired) boards=[\(boardSummaries.joined(separator: " | "))] sampleDiagnostics=[\(recognitionDiagnostics.joined(separator: " || "))]"
        )
        invalidateRecognitionBatch()
        return error
    }

    private func invalidateRecognitionBatch() {
        candidateSignature = nil
        candidateSquareSignatures = nil
        candidateCount = 0
        resetRecognitionSampling()
        needsConfirmedReadAfterFailure = true
    }

    private static func boardDifference(_ lhs: [String?], _ rhs: [String?]) -> String {
        guard lhs.count == 90, rhs.count == 90 else { return "invalid_board_size" }
        return (0..<90).compactMap { index in
            guard lhs[index] != rhs[index] else { return nil }
            return "\(coordinate(index)){inferred=\(lhs[index] ?? "."),classified=\(rhs[index] ?? ".")}"
        }.joined(separator: ",")
    }

    private func calibrate(
        _ frame: JJVisualFrame,
        expectedBoard: [String?]?
    ) throws -> JJVisualCalibration {
        try calibrateVisibleBoard(frame, expectedBoard: expectedBoard)
    }

    private func calibrateVisibleBoard(
        _ frame: JJVisualFrame,
        expectedBoard: [String?]?
    ) throws -> JJVisualCalibration {
        let minimumY = Int(Double(frame.height) * 0.18)
        let maximumY = Int(Double(frame.height) * 0.84)
        guard maximumY - minimumY > 200 else {
            throw JJVisualBoardReaderError.standardBoardNotFound
        }

        var verticalScore = [Double](repeating: 0, count: frame.width)
        for y in minimumY...maximumY {
            for x in 0..<frame.width {
                let color = frame.rgb(x: x, y: y)
                let gray = 0.299 * color.0 + 0.587 * color.1 + 0.114 * color.2
                if gray < 118 { verticalScore[x] += 1 }
            }
        }
        guard let xMatch = Self.bestGrid(
            score: verticalScore,
            count: 9,
            startRange: Int(Double(frame.width) * 0.03)...Int(Double(frame.width) * 0.18),
            stepRange: Int(Double(frame.width) * 0.06)...Int(Double(frame.width) * 0.14)
        ) else {
            throw JJVisualBoardReaderError.standardBoardNotFound
        }

        var rowCounts = [Int](repeating: 0, count: frame.height)
        for y in minimumY...maximumY {
            for x in 0..<frame.width {
                let color = frame.rgb(x: x, y: y)
                if Self.isWarmPiece(color.0, color.1, color.2) {
                    rowCounts[y] += 1
                }
            }
        }
        let rowProfile = Self.smoothed(rowCounts, radius: 2)
        let xLines = (0..<9).map {
            Double(xMatch.start + $0 * xMatch.step)
        }
        let peaks = Self.rowPeaks(
            profile: rowProfile,
            range: minimumY...maximumY,
            threshold: max(12, Int(Double(frame.width) * 0.025)),
            minimumDistance: max(12, Int(Double(xMatch.step) * 0.40))
        )
        let debugVisual = ProcessInfo.processInfo.environment["JJ_VISUAL_DEBUG"] == "1"
        if debugVisual {
            fputs(
                "视觉标定 x=\(xMatch.start) step=\(xMatch.step) peaks=\(peaks)\n",
                stderr
            )
        }

        var candidates: [(score: Double, top: Int, bottom: Int, step: Double)] = []
        for top in peaks {
            for bottom in peaks where bottom > top {
                let separation = Double(bottom - top)
                guard separation >= Double(xMatch.step) * 7.5,
                      separation <= Double(xMatch.step) * 10.5 else {
                    continue
                }
                let step = separation / 9
                guard step >= Double(xMatch.step) * 0.85,
                      step <= Double(xMatch.step) * 1.15 else {
                    continue
                }
                let rankScore = [0, 2, 3, 6, 7, 9].reduce(0.0) { total, rank in
                    let y = top + Int((Double(rank) * step).rounded())
                    guard y >= 0, y < rowProfile.count else { return total }
                    return total + Double(rowProfile[y])
                }
                let backRankOccupancy = Self.occupancyCount(
                    frame: frame,
                    xLines: xLines,
                    y: Double(top),
                    xStep: Double(xMatch.step),
                    yStep: step
                ) + Self.occupancyCount(
                    frame: frame,
                    xLines: xLines,
                    y: Double(bottom),
                    xStep: Double(xMatch.step),
                    yStep: step
                )
                if debugVisual,
                   [311, 894].contains(top) || [311, 894].contains(bottom) {
                    fputs(
                        "视觉标定候选 y=\(top)..\(bottom) step=\(step) backRank=\(backRankOccupancy) rankScore=\(rankScore)\n",
                        stderr
                    )
                }
                guard backRankOccupancy >= 12 else { continue }
                let spacingPenalty = abs(step - Double(xMatch.step)) * 40
                candidates.append((
                    rankScore + Double(backRankOccupancy) * 20 - spacingPenalty,
                    top,
                    bottom,
                    step
                ))
            }
        }
        guard let selected = candidates.max(by: { $0.score < $1.score }) else {
            throw JJVisualBoardReaderError.standardBoardNotFound
        }
        if debugVisual {
            fputs(
                "视觉标定 y=\(selected.top)..\(selected.bottom) step=\(selected.step) score=\(selected.score)\n",
                stderr
            )
        }

        let estimatedYLines = (0...9).map {
            Double(selected.top) + Double($0) * selected.step
        }
        var knownRanks: [Double] = []
        var knownY: [Double] = []
        let xStart = max(0, Int(xLines[0]))
        let xEnd = min(frame.width - 1, Int(xLines[8]))
        for rank in 0...9 {
            let estimate = estimatedYLines[rank]
            let halfWindow = selected.step * 0.30
            let lower = max(minimumY, Int((estimate - halfWindow).rounded(.down)))
            let upper = min(maximumY, Int((estimate + halfWindow).rounded(.up)))
            guard lower < upper,
                  let refined = Self.warmYCentroid(
                      frame: frame,
                      yRange: lower..<(upper + 1),
                      xRange: xStart...xEnd
                  ) else {
                continue
            }
            knownRanks.append(Double(rank))
            knownY.append(refined)
        }
        guard knownRanks.count >= 4 else {
            throw JJVisualBoardReaderError.standardBoardNotFound
        }
        let yCurve = Self.fitQuadratic(xs: knownRanks, ys: knownY)
        let yLines = (0...9).map { yCurve(Double($0)) }
        if debugVisual {
            fputs("视觉标定 横线=\(yLines)\n", stderr)
        }
        guard zip(yLines, yLines.dropFirst()).allSatisfy({ $0 < $1 }) else {
            throw JJVisualBoardReaderError.standardBoardNotFound
        }

        let xStep = Double(xMatch.step)
        let yStep = (yLines[9] - yLines[0]) / 9
        guard xStep > 12, yStep > 12 else {
            throw JJVisualBoardReaderError.standardBoardNotFound
        }
        let topRed = Self.backRankRedFraction(
            frame: frame,
            xLines: xLines,
            y: yLines[0],
            xStep: xStep,
            yStep: yStep
        )
        let bottomRed = Self.backRankRedFraction(
            frame: frame,
            xLines: xLines,
            y: yLines[9],
            xStep: xStep,
            yStep: yStep
        )
        let mirrored = topRed > bottomRed + 0.15

        if let standard = try? frame.withReadableCalibration(
            xLines: xLines,
            yLines: yLines,
            xStep: xStep,
            yStep: yStep,
            mirrored: mirrored
        ) {
            return standard
        }

        if let midgame = try? calibrateMidgame(frame) {
            return midgame
        }

        // A first pawn advance changes opening occupancy. Locate the horizontal
        // grid independently; ingest still validates every piece and the move.
        if enablePieceRecognition, expectedBoard == Self.standardBoard() {
            var horizontal = [Double](repeating: 0, count: frame.height)
            for y in minimumY...maximumY {
                for x in xStart...xEnd {
                    let color = frame.rgb(x: x, y: y)
                    if 0.299 * color.0 + 0.587 * color.1 + 0.114 * color.2 < 118 {
                        horizontal[y] += 1
                    }
                }
            }
            if let grid = Self.bestGrid(score: horizontal, count: 10,
                startRange: max(0, selected.top - xMatch.step / 2)...(selected.top + xMatch.step / 2),
                stepRange: Int(xStep * 0.88)...Int(xStep * 1.1)) {
                let lines = (0...9).map { Double(grid.start + $0 * grid.step) }
                let red = [0, 9].map { Self.backRankRedFraction(frame: frame, xLines: xLines,
                    y: lines[$0], xStep: xStep, yStep: Double(grid.step)) }
                return JJVisualCalibration(xLines: xLines.map { $0 / Double(frame.width) },
                    yLines: lines.map { $0 / Double(frame.height) }, xStep: xStep / Double(frame.width),
                    yStep: Double(grid.step) / Double(frame.height), mirrored: red[0] > red[1] + 0.15,
                    resetToStandardBoard: false)
            }
        }

        guard let expectedBoard,
              expectedBoard.count == 90,
              Self.matchesOccupancy(
                  frame: frame,
                  board: expectedBoard,
                  xLines: xLines,
                  yLines: yLines,
                  xStep: xStep,
                  yStep: yStep,
                  mirrored: mirrored
              ) else {
            throw JJVisualBoardReaderError.standardBoardNotFound
        }
        return JJVisualCalibration(
            xLines: xLines.map { $0 / Double(frame.width) },
            yLines: yLines.map { $0 / Double(frame.height) },
            xStep: xStep / Double(frame.width),
            yStep: yStep / Double(frame.height),
            mirrored: mirrored,
            resetToStandardBoard: false
        )
    }

    private static func rowPeaks(
        profile: [Int],
        range: ClosedRange<Int>,
        threshold: Int,
        minimumDistance: Int
    ) -> [Int] {
        var peaks: [Int] = []
        for y in range where y > 0 && y + 1 < profile.count {
            guard profile[y] >= threshold,
                  profile[y] >= profile[y - 1],
                  profile[y] >= profile[y + 1] else {
                continue
            }
            if let last = peaks.last, y - last < minimumDistance {
                if profile[y] > profile[last] {
                    peaks[peaks.count - 1] = y
                }
            } else {
                peaks.append(y)
            }
        }
        return peaks
    }

    private static func occupancyCount(
        frame: JJVisualFrame,
        xLines: [Double],
        y: Double,
        xStep: Double,
        yStep: Double
    ) -> Int {
        xLines.reduce(0) { count, x in
            let color = patchColor(
                frame: frame,
                centerX: x,
                centerY: y,
                xRadius: xStep * 0.28,
                yRadius: yStep * 0.28
            )
            return count + (color.warmFraction >= 0.14 ? 1 : 0)
        }
    }

    private static func matchesOccupancy(
        frame: JJVisualFrame,
        board: [String?],
        xLines: [Double],
        yLines: [Double],
        xStep: Double,
        yStep: Double,
        mirrored: Bool
    ) -> Bool {
        var occupiedMatches = 0
        var occupiedTotal = 0
        var emptyMatches = 0
        var emptyTotal = 0
        for rank in 0..<10 {
            for file in 0..<9 {
                let boardRank = mirrored ? 9 - rank : rank
                let boardFile = mirrored ? 8 - file : file
                let piece = board[boardRank * 9 + boardFile]
                let color = patchColor(
                    frame: frame,
                    centerX: xLines[file],
                    centerY: yLines[rank],
                    xRadius: xStep * 0.28,
                    yRadius: yStep * 0.28
                )
                if piece == nil {
                    emptyTotal += 1
                    if color.warmFraction < 0.14 { emptyMatches += 1 }
                } else {
                    occupiedTotal += 1
                    if color.warmFraction >= 0.14 { occupiedMatches += 1 }
                }
            }
        }
        let occupiedRatio = occupiedTotal == 0 ? 1 : Double(occupiedMatches) / Double(occupiedTotal)
        let emptyRatio = emptyTotal == 0 ? 1 : Double(emptyMatches) / Double(emptyTotal)
        return occupiedRatio >= 0.90 && emptyRatio >= 0.82
    }

    private func calibrateStandardOpening(_ frame: JJVisualFrame) throws -> JJVisualCalibration {
        let minimumY = Int(Double(frame.height) * 0.18)
        let maximumY = Int(Double(frame.height) * 0.84)
        guard maximumY > minimumY else { throw JJVisualBoardReaderError.standardBoardNotFound }

        var rowCounts = [Int](repeating: 0, count: frame.height)
        for y in minimumY...maximumY {
            var count = 0
            for x in 0..<frame.width {
                let color = frame.rgb(x: x, y: y)
                if Self.isWarmPiece(color.0, color.1, color.2) {
                    count += 1
                }
            }
            rowCounts[y] = count
        }
        let smoothed = Self.smoothed(rowCounts, radius: 2)
        let rowThreshold = max(12, Int(Double(frame.width) * 0.018))
        let pieceBands = Self.bands(
            values: smoothed,
            range: minimumY...maximumY,
            threshold: rowThreshold,
            maximumGap: 2,
            minimumLength: 10
        ).compactMap { band -> (Range<Int>, [Double], Int)? in
            let centers = Self.xCenters(in: band, frame: frame)
            guard [2, 5, 9].contains(centers.count) else { return nil }
            return (band, centers, centers.count)
        }

        let ninePieceBands = pieceBands.filter { $0.2 == 9 }.sorted { $0.0.lowerBound < $1.0.lowerBound }
        guard let topBand = ninePieceBands.first,
              let bottomBand = ninePieceBands.last,
              topBand.0 != bottomBand.0 else {
            throw JJVisualBoardReaderError.standardBoardNotFound
        }
        let xCenters = topBand.1
        guard xCenters.count == 9 else { throw JJVisualBoardReaderError.standardBoardNotFound }
        let horizontalDifference = zip(xCenters, bottomBand.1).map { abs($0 - $1) }.max() ?? .infinity
        guard horizontalDifference <= 12 else {
            throw JJVisualBoardReaderError.standardBoardNotFound
        }

        let topY = Self.warmYCentroid(frame: frame, yRange: topBand.0, xRange: 0...(frame.width - 1))
        let bottomY = Self.warmYCentroid(frame: frame, yRange: bottomBand.0, xRange: 0...(frame.width - 1))
        guard let topY, let bottomY, bottomY > topY else {
            throw JJVisualBoardReaderError.standardBoardNotFound
        }
        let estimatedStep = (bottomY - topY) / 9
        guard estimatedStep > 12 else { throw JJVisualBoardReaderError.standardBoardNotFound }
        let boardXStart = max(0, Int((xCenters[0] - estimatedStep).rounded(.down)))
        let boardXEnd = min(frame.width - 1, Int((xCenters[8] + estimatedStep).rounded(.up)))
        var knownRanks = [0.0, 9.0]
        var knownY = [topY, bottomY]
        for rank in [2.0, 3.0, 6.0, 7.0] {
            let estimate = topY + rank * estimatedStep
            let halfWindow = estimatedStep * 0.42
            let lower = max(minimumY, Int((estimate - halfWindow).rounded(.down)))
            let upper = min(maximumY, Int((estimate + halfWindow).rounded(.up)))
            guard lower < upper,
                  let refined = Self.warmYCentroid(
                      frame: frame,
                      yRange: lower..<(upper + 1),
                      xRange: boardXStart...boardXEnd
                  ) else {
                throw JJVisualBoardReaderError.standardBoardNotFound
            }
            knownRanks.append(rank)
            knownY.append(refined)
        }
        let quadratic = Self.fitQuadratic(xs: knownRanks, ys: knownY)
        let yCenters = (0...9).map { quadratic(Double($0)) }
        guard zip(yCenters, yCenters.dropFirst()).allSatisfy({ $0 < $1 }) else {
            throw JJVisualBoardReaderError.standardBoardNotFound
        }

        let xStep = (xCenters[8] - xCenters[0]) / 8
        let yStep = (yCenters[9] - yCenters[0]) / 9
        guard xStep > 12, yStep > 12 else {
            throw JJVisualBoardReaderError.standardBoardNotFound
        }

        let topRed = Self.backRankRedFraction(
            frame: frame,
            xLines: xCenters,
            y: topY,
            xStep: xStep,
            yStep: yStep
        )
        let bottomRed = Self.backRankRedFraction(
            frame: frame,
            xLines: xCenters,
            y: bottomY,
            xStep: xStep,
            yStep: yStep
        )
        let mirrored = topRed > bottomRed + 0.15
        let initial = try frame.withReadableCalibration(
            xLines: xCenters,
            yLines: yCenters,
            xStep: xStep,
            yStep: yStep,
            mirrored: mirrored
        )
        return initial
    }

    private func calibrateMidgame(_ frame: JJVisualFrame) throws -> JJVisualCalibration {
        let minimumY = Int(Double(frame.height) * 0.18)
        let maximumY = Int(Double(frame.height) * 0.84)
        guard maximumY > minimumY else { throw JJVisualBoardReaderError.standardBoardNotFound }

        var rowCounts = [Int](repeating: 0, count: frame.height)
        for y in minimumY...maximumY {
            for x in 0..<frame.width {
                let color = frame.rgb(x: x, y: y)
                if Self.isWarmPiece(color.0, color.1, color.2) {
                    rowCounts[y] += 1
                }
            }
        }
        let rowBands = Self.bands(
            values: Self.smoothed(rowCounts, radius: 2),
            range: minimumY...maximumY,
            threshold: max(12, Int(Double(frame.width) * 0.018)),
            maximumGap: 2,
            minimumLength: 10
        )
        let wideBands = rowBands.compactMap { band -> (Range<Int>, Range<Int>)? in
            let warm = rowCounts[band].reduce(0, +)
            let density = Double(warm) / Double(frame.width * band.count)
            var activeX: [Int] = []
            for x in 0..<frame.width {
                if band.contains(where: {
                    let color = frame.rgb(x: x, y: $0)
                    return Self.isWarmPiece(color.0, color.1, color.2)
                }) {
                    activeX.append(x)
                }
            }
            guard density > 0.32,
                  let first = activeX.first,
                  let last = activeX.last,
                  last - first > Int(Double(frame.width) * 0.72) else {
                return nil
            }
            return (band, first..<last)
        }
        guard let topBand = wideBands.first, let bottomBand = wideBands.last,
              topBand.0 != bottomBand.0,
              let topY = Self.warmYCentroid(
                  frame: frame,
                  yRange: topBand.0,
                  xRange: topBand.1.lowerBound...(topBand.1.upperBound - 1)
              ),
              let bottomY = Self.warmYCentroid(
                  frame: frame,
                  yRange: bottomBand.0,
                  xRange: bottomBand.1.lowerBound...(bottomBand.1.upperBound - 1)
              ),
              bottomY > topY else {
            throw JJVisualBoardReaderError.standardBoardNotFound
        }

        let yEstimate = (bottomY - topY) / 9
        var verticalScore = [Double](repeating: 0, count: frame.width)
        for y in topBand.0.lowerBound..<bottomBand.0.upperBound {
            for x in 1..<(frame.width - 1) {
                let color = frame.rgb(x: x, y: y)
                let gray = 0.299 * color.0 + 0.587 * color.1 + 0.114 * color.2
                if gray < 118 { verticalScore[x] += 1 }
            }
        }
        guard let xMatch = Self.bestGrid(
            score: verticalScore,
            count: 9,
            startRange: Int(Double(frame.width) * 0.03)...Int(Double(frame.width) * 0.18),
            stepRange: Int(Double(frame.width) * 0.06)...Int(Double(frame.width) * 0.14)
        ) else {
            throw JJVisualBoardReaderError.standardBoardNotFound
        }

        let boardLeft = xMatch.start - Int(Double(xMatch.step) * 0.25)
        let boardRight = xMatch.start + 8 * xMatch.step + Int(Double(xMatch.step) * 0.25)
        var horizontalScore = [Double](repeating: 0, count: frame.height)
        for y in 1..<(frame.height - 1) {
            for x in max(0, boardLeft)..<min(frame.width, boardRight) {
                let color = frame.rgb(x: x, y: y)
                let gray = 0.299 * color.0 + 0.587 * color.1 + 0.114 * color.2
                if gray < 118 { horizontalScore[y] += 1 }
            }
        }
        guard let yMatch = Self.bestGrid(
            score: horizontalScore,
            count: 10,
            startRange: Int(topY - yEstimate * 0.45)...Int(topY + yEstimate * 0.45),
            stepRange: Int(yEstimate * 0.88)...Int(yEstimate * 1.12)
        ) else {
            throw JJVisualBoardReaderError.standardBoardNotFound
        }

        let xLines = (0..<9).map { Double(xMatch.start + $0 * xMatch.step) }
        let yLines = (0..<10).map { Double(yMatch.start + $0 * yMatch.step) }
        let xStep = Double(xMatch.step)
        let yStep = Double(yMatch.step)
        let topRed = Self.backRankRedFraction(
            frame: frame,
            xLines: xLines,
            y: yLines[0],
            xStep: xStep,
            yStep: yStep
        )
        let bottomRed = Self.backRankRedFraction(
            frame: frame,
            xLines: xLines,
            y: yLines[9],
            xStep: xStep,
            yStep: yStep
        )
        return JJVisualCalibration(
            xLines: xLines.map { $0 / Double(frame.width) },
            yLines: yLines.map { $0 / Double(frame.height) },
            xStep: xStep / Double(frame.width),
            yStep: yStep / Double(frame.height),
            mirrored: topRed > bottomRed + 0.15,
            resetToStandardBoard: false
        )
    }

    /// Legacy occupancy-only path used by isolated geometry tests. Production
    /// capture always enables Paddi full-board recognition and derives the
    /// single move from the 90 classified squares instead of this heuristic.
    private func recognizeChanges(
        _ frame: JJVisualFrame,
        calibration: JJVisualCalibration,
        previousBoard: [String?]?,
        previousSignatures: [UInt64]?,
        currentSignatures: [UInt64]
    ) throws -> InferredChange? {
        guard let previousBoard, let previousSignatures,
              previousBoard.count == 90,
              previousSignatures.count == 90,
              currentSignatures.count == 90 else {
            throw JJVisualBoardReaderError.lowConfidenceDiagnostic("缺少完整的前后棋盘签名，无法确认局面变化")
        }
        let changed = (0..<90).filter {
            previousSignatures[$0] != currentSignatures[$0]
        }
        let occupancy = (0..<90).map {
            Self.isOccupied(square: $0, frame: frame, calibration: calibration)
        }
        let occupancyChanges = (0..<90).filter {
            occupancy[$0] != (previousBoard[$0] != nil)
        }
        if let expectedMove {
            let sourceEmpty = !occupancy[expectedMove.source]
            let targetOccupied = occupancy[expectedMove.target]
            if sourceEmpty, targetOccupied,
               let movingPiece = previousBoard[expectedMove.source],
               Self.side(of: movingPiece) == currentSide {
                var board = previousBoard
                board[expectedMove.source] = nil
                board[expectedMove.target] = movingPiece
                let nextSide = currentSide == "red" ? "black" : "red"
                if Self.positionHash(board: board, side: nextSide)
                    == expectedMove.expectedAfterHash {
                    return InferredChange(board: board)
                }
            }
            let changedNames = changed.map(Self.coordinate).joined(separator: ",")
            let occupancyNames = occupancyChanges.map(Self.coordinate).joined(separator: ",")
            let sourcePiece = previousBoard[expectedMove.source] ?? "empty"
            throw JJVisualBoardReaderError.lowConfidenceDiagnostic(
                "AI 预期着法未被精确确认：expectedMove=\(Self.coordinate(expectedMove.source))-\(Self.coordinate(expectedMove.target)) sourceEmpty=\(sourceEmpty) targetOccupied=\(targetOccupied) sourcePiece=\(sourcePiece) changedSquares=[\(changedNames)] occupancyChanges=[\(occupancyNames)]；拒绝将其他棋盘变化当作 AI 着法"
            )
        }
        if occupancyChanges.count == 2 {
            let sources = occupancyChanges.filter {
                previousBoard[$0] != nil && !occupancy[$0]
            }
            let targets = occupancyChanges.filter {
                previousBoard[$0] == nil && occupancy[$0]
            }
            if sources.count == 1, targets.count == 1,
               let source = sources.first, let target = targets.first,
               let movingPiece = previousBoard[source],
               Self.side(of: movingPiece) == currentSide {
                var board = previousBoard
                board[source] = nil
                board[target] = movingPiece
                return InferredChange(board: board)
            }
        }
        if occupancyChanges.isEmpty && !changed.isEmpty {
            return nil
        }
        if occupancyChanges.count == 1,
           let source = occupancyChanges.first(where: {
               previousBoard[$0] != nil && !occupancy[$0]
           }) {
            let targets = changed.filter {
                $0 != source && previousBoard[$0] != nil && occupancy[$0]
            }
            if targets.count == 1, let target = targets.first,
               let movingPiece = previousBoard[source],
               Self.side(of: movingPiece) == currentSide {
                var board = previousBoard
                board[source] = nil
                board[target] = movingPiece
                return InferredChange(board: board)
            }
        }
        let changedNames = changed.map(Self.coordinate).joined(separator: ",")
        let occupancyNames = occupancyChanges.map(Self.coordinate).joined(separator: ",")
        let occupancyDetails = occupancyChanges.map { square in
            let previousPiece = previousBoard[square] ?? "."
            let previousSide = previousBoard[square].map(Self.side(of:)) ?? "-"
            let boardRank = square / 9
            let boardFile = square % 9
            let displayRank = calibration.mirrored ? 9 - boardRank : boardRank
            let displayFile = calibration.mirrored ? 8 - boardFile : boardFile
            let color = Self.patchColor(
                frame: frame,
                centerX: calibration.xLines[displayFile] * Double(frame.width),
                centerY: calibration.yLines[displayRank] * Double(frame.height),
                xRadius: calibration.xStep * Double(frame.width) * 0.28,
                yRadius: calibration.yStep * Double(frame.height) * 0.28
            )
            return "\(Self.coordinate(square)){before=\(previousPiece),side=\(previousSide),nowOccupied=\(occupancy[square]),warmFraction=\(String(format: "%.3f", color.warmFraction))}"
        }.joined(separator: ",")
        let candidateMoveDetails: String
        if occupancyChanges.count == 2,
           let source = occupancyChanges.first(where: { previousBoard[$0] != nil && !occupancy[$0] }),
           let target = occupancyChanges.first(where: { previousBoard[$0] == nil && occupancy[$0] }),
           let piece = previousBoard[source] {
            candidateMoveDetails = "candidateMove=\(Self.coordinate(source))-\(Self.coordinate(target)) piece=\(piece) pieceSide=\(Self.side(of: piece)) expectedSide=\(currentSide)"
        } else {
            candidateMoveDetails = "candidateMove=none expectedSide=\(currentSide)"
        }
        throw JJVisualBoardReaderError.lowConfidenceDiagnostic(
            "sideToMove=\(currentSide) changedSquares=[\(changedNames)] occupancyChanges=[\(occupancyNames)] occupancyDetails=[\(occupancyDetails)] \(candidateMoveDetails) expectedMove=none"
        )
    }

    private struct CaptureReference {
        let board: [String?]
        let target: Int
        let fingerprint: UInt64
    }

    private func recognize(
        _ frame: JJVisualFrame,
        calibration: JJVisualCalibration,
        previousBoard: [String?]? = nil,
        unchangedSquareIndices: Set<Int> = [],
        recoveringSide: String? = nil,
        captureReference: CaptureReference? = nil
    ) throws -> [String?] {
        do {
            let result = try JJPaddiRecognitionWorker.shared.recognize(
                frame: frame,
                xLines: calibration.xLines,
                yLines: calibration.yLines,
                redAtTop: calibration.mirrored
            )
            lastPieceDiagnostics = result.diagnostics
            let board: [String?]
            if let previousBoard {
                let reusedUncertain = Set(result.uncertainSquares).intersection(unchangedSquareIndices)
                if !reusedUncertain.isEmpty {
                    let coordinates = reusedUncertain.sorted().map(Self.coordinate).joined(separator: ",")
                    fputs(
                        "JJ_PADDI_STABLE_FALLBACK reusedUncertainSquares=[\(coordinates)] unchangedSquares=\(unchangedSquareIndices.count)\n",
                        stderr
                    )
                    fflush(stderr)
                }
                let recentSamples = recognitionBoards.suffix(2)
                let corroboratingBoard = recentSamples.count == 2 && recentSamples.first == recentSamples.last
                    ? recentSamples.last : nil
                do {
                    board = try Self.reconcileTrackedSample(
                        recognizedBoard: result.board,
                        previousBoard: previousBoard,
                        unchangedSquareIndices: unchangedSquareIndices,
                        uncertainSquareIndices: Set(result.uncertainSquares),
                        classes: result.classes,
                        sideToMove: recoveringSide,
                        corroboratingBoard: corroboratingBoard,
                        isOccupied: { Self.isOccupied(square: $0, frame: frame, calibration: calibration) },
                        visiblePieceSide: { Self.visiblePieceSide(square: $0, frame: frame, calibration: calibration) }
                    )
                } catch JJVisualBoardReaderError.lowConfidenceDiagnostic(let detail) {
                    let unresolved = Set(result.uncertainSquares).subtracting(unchangedSquareIndices)
                    guard recoveringSide != nil, unresolved.count == 1, let target = unresolved.first,
                          previousBoard[target] != nil else { throw JJVisualBoardReaderError.lowConfidenceDiagnostic(detail) }
                    let coordinate = Self.coordinate(target)
                    let glyphDetail = result.diagnostics.first(where: { $0.hasPrefix("\(coordinate){") }) ?? coordinate
                    let opticalSide = Self.visiblePieceSide(square: target, frame: frame, calibration: calibration) ?? "unknown"
                    throw JJVisualBoardReaderError.lowConfidenceDiagnostic(
                        "\(detail) captureTarget=\(glyphDetail) opticalSide=\(opticalSide)"
                    )
                }
            } else if let reference = captureReference, result.uncertainSquares == [reference.target],
                      let rechecked = Self.reconcileFreshCaptureSample(
                        recognizedBoard: result.board, expectedBoard: reference.board,
                        uncertainSquares: result.uncertainSquares, classes: result.classes, target: reference.target,
                        fingerprintMatches: Self.squareSignatures(frame, calibration: calibration)[reference.target] == reference.fingerprint,
                        observedSide: Self.visiblePieceSide(square: reference.target, frame: frame, calibration: calibration)
                      ) {
                board = rechecked
            } else {
                guard result.uncertainSquares.isEmpty else {
                    let details = result.diagnostics.filter { $0.contains("accepted=false") }
                    throw JJVisualBoardReaderError.lowConfidenceDiagnostic(
                        "paddiRecognition=lowConfidence uncertain=[\(details.joined(separator: ","))]"
                    )
                }
                board = result.board
            }
            try Self.validateRecognizedBoard(board)
            return board
        } catch {
            lastPieceDiagnostics = [error.localizedDescription]
            throw error
        }
    }

    /// Resolve a single uncertain destination with strong evidence from the
    /// source square, glyph, board rules and (for captures) changed piece color.
    /// The caller still requires three adjacent identical reconciled boards.
    static func reconcileTrackedSample(
        recognizedBoard: [String?],
        previousBoard: [String?],
        unchangedSquareIndices: Set<Int>,
        uncertainSquareIndices: Set<Int>,
        classes: String,
        sideToMove: String?,
        corroboratingBoard: [String?]? = nil,
        isOccupied: (Int) -> Bool,
        visiblePieceSide: (Int) -> String? = { _ in nil }
    ) throws -> [String?] {
        let unresolved = uncertainSquareIndices.subtracting(unchangedSquareIndices)
        func strictlyReconcile() throws -> [String?] {
            try reconcileStableSquares(recognizedBoard: recognizedBoard, previousBoard: previousBoard,
                                       unchangedSquareIndices: unchangedSquareIndices,
                                       uncertainSquareIndices: uncertainSquareIndices)
        }
        guard recognizedBoard.count == 90, previousBoard.count == 90,
              let sideToMove, unresolved.count == 1, let target = unresolved.first,
              (0..<90).contains(target) else {
            return try strictlyReconcile()
        }
        let rawClasses = Array(classes)
        guard rawClasses.count == 90, isOccupied(target) else { return try strictlyReconcile() }
        let classified = try reconcileStableSquares(
            recognizedBoard: recognizedBoard, previousBoard: previousBoard,
            unchangedSquareIndices: unchangedSquareIndices,
            uncertainSquareIndices: uncertainSquareIndices.subtracting([target])
        )
        let changes = (0..<90).filter { $0 != target && classified[$0] != previousBoard[$0] }
        guard let source = changes.first, changes.count == 1,
              let piece = previousBoard[source], classified[source] == nil,
              Self.side(of: piece) == sideToMove, !isOccupied(source) else { return try strictlyReconcile() }
        let raw = Self.paddiPiece(rawClasses[target])
        var recovered = classified
        recovered[target] = piece
        if let captured = previousBoard[target] {
            // Occupancy alone says nothing about a capture. Require the exact
            // incoming piece and an independent optical check of its side.
            guard Self.side(of: captured) != sideToMove, raw == piece,
                  visiblePieceSide(target) == sideToMove else { return try strictlyReconcile() }
        } else {
            // An empty top class can only corroborate a board already seen in
            // two matching earlier reads, and never qualifies for a capture.
            guard raw == piece || (raw == "." && recovered == corroboratingBoard) else {
                return try strictlyReconcile()
            }
        }
        guard JJXiangqiRules.inferSingleMove(from: previousBoard, to: recovered, side: sideToMove) != nil else {
            return try strictlyReconcile()
        }
        return recovered
    }

    /// A fresh preflight frame may reuse exactly the just-confirmed capture
    /// destination, but only if its fingerprint, raw glyph, optical side and
    /// every one of the other 89 newly read squares agree with that board.
    static func reconcileFreshCaptureSample(
        recognizedBoard: [String?], expectedBoard: [String?], uncertainSquares: [Int],
        classes: String, target: Int, fingerprintMatches: Bool, observedSide: String?
    ) -> [String?]? {
        let rawClasses = Array(classes)
        guard recognizedBoard.count == 90, expectedBoard.count == 90, rawClasses.count == 90,
              (0..<90).contains(target), uncertainSquares == [target], fingerprintMatches,
              let expected = expectedBoard[target], observedSide == Self.side(of: expected),
              Self.paddiPiece(rawClasses[target]) == expected else { return nil }
        var board = recognizedBoard
        board[target] = expected
        return board == expectedBoard ? board : nil
    }

    private static func paddiPiece(_ raw: Character) -> String {
        let glyph = String(raw)
        return ["N": "H", "n": "h", "B": "E", "b": "e"][glyph] ?? glyph
    }

    /// Reuse a previously confirmed piece only when its visual signature is
    /// unchanged. All unresolved changed squares require separate evidence.
    static func reconcileStableSquares(
        recognizedBoard: [String?],
        previousBoard: [String?],
        unchangedSquareIndices: Set<Int>,
        uncertainSquareIndices: Set<Int>
    ) throws -> [String?] {
        guard recognizedBoard.count == 90, previousBoard.count == 90,
              unchangedSquareIndices.allSatisfy({ (0..<90).contains($0) }),
              uncertainSquareIndices.allSatisfy({ (0..<90).contains($0) }) else {
            throw JJVisualBoardReaderError.lowConfidenceDiagnostic(
                "paddiRecognition=stableSquareFallback invalidInput"
            )
        }
        let unresolved = uncertainSquareIndices.subtracting(unchangedSquareIndices)
        guard unresolved.isEmpty else {
            let squares = unresolved.sorted().map(Self.coordinate).joined(separator: ",")
            throw JJVisualBoardReaderError.lowConfidenceDiagnostic(
                "paddiRecognition=lowConfidence changedSquares=[\(squares)]"
            )
        }
        var board = recognizedBoard
        for index in unchangedSquareIndices {
            board[index] = previousBoard[index]
        }
        return board
    }

    public static func validateRecognizedBoard(_ board: [String?]) throws {
        guard board.count == 90 else {
            throw JJVisualBoardReaderError.lowConfidenceDiagnostic(
                "boardValidation=invalid_square_count actual=\(board.count) expected=90"
            )
        }
        let maximumCounts = ["k": 1, "a": 2, "e": 2, "h": 2, "r": 2, "c": 2, "p": 5]
        var counts: [String: Int] = [:]
        var violations: [String] = []
        for (square, piece) in board.enumerated() {
            guard let piece else { continue }
            guard let lower = piece.lowercased().first.map(String.init),
                  let maximum = maximumCounts[lower] else {
                violations.append("\(Self.coordinate(square)){unknownPiece=\(piece)}")
                continue
            }
            counts[piece, default: 0] += 1
            if counts[piece, default: 0] > maximum {
                violations.append("\(piece){countExceeded=\(counts[piece, default: 0])}")
            }
            let rank = square / 9
            let file = square % 9
            if lower == "k" || lower == "a" {
                let inPalace = (3...5).contains(file)
                    && (piece.first?.isUppercase == true ? (7...9).contains(rank) : (0...2).contains(rank))
                if !inPalace {
                    violations.append("\(Self.coordinate(square)){outsidePalace=\(piece)}")
                }
            } else if lower == "e" {
                let crossedRiver = piece.first?.isUppercase == true ? rank < 5 : rank > 4
                if crossedRiver {
                    violations.append("\(Self.coordinate(square)){elephantCrossedRiver=\(piece)}")
                }
            }
        }
        for general in ["k", "K"] where counts[general, default: 0] != 1 {
            violations.append("general=\(general){count=\(counts[general, default: 0]) expected=1}")
        }
        guard violations.isEmpty else {
            throw JJVisualBoardReaderError.lowConfidenceDiagnostic(
                "boardValidation=failed violations=[\(violations.joined(separator: ";"))] counts=[\(counts.keys.sorted().map { "\($0):\(counts[$0] ?? 0)" }.joined(separator: ","))]"
            )
        }
    }

    private static func isOccupied(
        square: Int,
        frame: JJVisualFrame,
        calibration: JJVisualCalibration
    ) -> Bool {
        // Dim last-move overlays should not count as a piece.
        Self.squareColor(square: square, frame: frame, calibration: calibration, radius: 0.28).warmFraction >= 0.22
    }

    private static func visiblePieceSide(square: Int, frame: JJVisualFrame, calibration: JJVisualCalibration) -> String? {
        let center = squareCenter(square: square, frame: frame, calibration: calibration)
        return visiblePieceSide(frame: frame, centerX: center.x, centerY: center.y,
                                xStep: calibration.xStep * Double(frame.width), yStep: calibration.yStep * Double(frame.height))
    }

    static func visiblePieceSide(frame: JJVisualFrame, centerX: Double, centerY: Double, xStep: Double, yStep: Double) -> String? {
        // Center the probe on the ink, not the rim or colored move marker.
        let color = patchColor(frame: frame, centerX: centerX, centerY: centerY,
                               xRadius: xStep * 0.20, yRadius: yStep * 0.20)
        guard color.warmFraction >= 0.22 else { return nil }
        if color.redFraction >= 0.19 { return "red" }
        if color.redFraction <= 0.06, color.darkFraction >= 0.18 { return "black" }
        return nil
    }

    private static func squareCenter(square: Int, frame: JJVisualFrame,
                                     calibration: JJVisualCalibration) -> (x: Double, y: Double) {
        let boardRank = square / 9
        let boardFile = square % 9
        let displayRank = calibration.mirrored ? 9 - boardRank : boardRank
        let displayFile = calibration.mirrored ? 8 - boardFile : boardFile
        return (calibration.xLines[displayFile] * Double(frame.width), calibration.yLines[displayRank] * Double(frame.height))
    }

    private static func squareColor(square: Int, frame: JJVisualFrame, calibration: JJVisualCalibration,
                                    radius: Double) -> (warmFraction: Double, redFraction: Double, darkFraction: Double) {
        let center = squareCenter(square: square, frame: frame, calibration: calibration)
        return patchColor(frame: frame, centerX: center.x, centerY: center.y,
                          xRadius: calibration.xStep * Double(frame.width) * radius,
                          yRadius: calibration.yStep * Double(frame.height) * radius)
    }


    private static func side(of piece: String) -> String {
        piece.first?.isUppercase == true ? "red" : "black"
    }

    private static func coordinate(_ square: Int) -> String {
        guard (0..<90).contains(square) else { return "?" }
        let file = UnicodeScalar(97 + square % 9).map(String.init) ?? "?"
        return "\(file)\(square / 9)"
    }

    private func snapshot(board: [String?], side: String, observedAt: UInt64) throws -> BridgeSnapshot {
        try BridgeSnapshot(
            gameID: gameID,
            board: board,
            sideToMove: side,
            phase: "playing",
            observedAt: observedAt,
            boardHash: Self.positionHash(board: board, side: side)
        )
    }

    private static func xCenters(in band: Range<Int>, frame: JJVisualFrame) -> [Double] {
        var counts = [Int](repeating: 0, count: frame.width)
        for y in band {
            for x in 0..<frame.width {
                let color = frame.rgb(x: x, y: y)
                if isWarmPiece(color.0, color.1, color.2) {
                    counts[x] += 1
                }
            }
        }
        let smoothed = smoothed(counts, radius: 1)
        let threshold = max(2, Int(Double(band.count) * 0.08))
        let runs = bands(
            values: smoothed,
            range: 0...(frame.width - 1),
            threshold: threshold,
            maximumGap: 2,
            minimumLength: 10
        )
        let total = runs.reduce(0) { $0 + $1.count }
        guard total > 0 else { return [] }
        let warmPixels = counts.reduce(0, +)
        let activeColumns = counts.indices.filter { counts[$0] > 0 }
        if runs.count != 9,
           warmPixels > Int(Double(frame.width * band.count) * 0.35),
           let minimumX = activeColumns.first,
           let maximumX = activeColumns.last,
           maximumX - minimumX > Int(Double(frame.width) * 0.72) {
            let span = Double(maximumX - minimumX)
            return (0..<9).map {
                Double(minimumX) + span * (Double($0) + 0.5) / 9
            }
        }
        return runs.map { run in
            var weighted = 0.0
            var weight = 0.0
            for x in run {
                let value = Double(smoothed[x])
                weighted += Double(x) * value
                weight += value
            }
            return weight > 0 ? weighted / weight : Double(run.lowerBound + run.upperBound - 1) / 2
        }
    }

    private static func patchColor(
        frame: JJVisualFrame,
        centerX: Double,
        centerY: Double,
        xRadius: Double,
        yRadius: Double
    ) -> (warmFraction: Double, redFraction: Double, darkFraction: Double) {
        var warm = 0
        var red = 0
        var dark = 0
        var total = 0
        for row in -3...3 {
            for column in -3...3 {
                if row * row + column * column > 10 { continue }
                let color = frame.rgbBilinear(
                    x: centerX + Double(column) / 3 * xRadius,
                    y: centerY + Double(row) / 3 * yRadius
                )
                total += 1
                if isWarmPiece(color.0, color.1, color.2) { warm += 1 }
                if color.0 > 145, color.0 - color.1 > 38 { red += 1 }
                if color.0 < 118, color.1 < 118, color.2 < 118 { dark += 1 }
            }
        }
        guard total > 0 else { return (0, 0, 0) }
        return (Double(warm) / Double(total), Double(red) / Double(total), Double(dark) / Double(total))
    }

    private static func refinedPieceCenter(
        frame: JJVisualFrame,
        centerX: Double,
        centerY: Double,
        xStep: Double,
        yStep: Double
    ) -> CGPoint {
        let minimumX = max(1, Int((centerX - xStep * 0.24).rounded(.down)))
        let maximumX = min(frame.width - 2, Int((centerX + xStep * 0.24).rounded(.up)))
        let minimumY = max(1, Int((centerY - yStep * 0.24).rounded(.down)))
        let maximumY = min(frame.height - 2, Int((centerY + yStep * 0.24).rounded(.up)))
        var weightedX = 0.0
        var weightedY = 0.0
        var weight = 0.0
        if minimumX < maximumX, minimumY < maximumY {
            for y in minimumY...maximumY {
                for x in minimumX...maximumX {
                    let color = frame.rgb(x: x, y: y)
                    guard isWarmPiece(color.0, color.1, color.2) else { continue }
                    weightedX += Double(x)
                    weightedY += Double(y)
                    weight += 1
                }
            }
        }
        guard weight > 10 else { return CGPoint(x: centerX, y: centerY) }
        return CGPoint(x: weightedX / weight, y: weightedY / weight)
    }

    private static func warmYCentroid(
        frame: JJVisualFrame,
        yRange: Range<Int>,
        xRange: ClosedRange<Int>
    ) -> Double? {
        var weighted = 0.0
        var weight = 0.0
        for y in yRange {
            var rowCount = 0
            for x in xRange {
                let color = frame.rgb(x: x, y: y)
                if isWarmPiece(color.0, color.1, color.2) {
                    rowCount += 1
                }
            }
            weighted += Double(y) * Double(rowCount)
            weight += Double(rowCount)
        }
        return weight > 0 ? weighted / weight : nil
    }

    private static func backRankRedFraction(
        frame: JJVisualFrame,
        xLines: [Double],
        y: Double,
        xStep: Double,
        yStep: Double
    ) -> Double {
        let samples = [0, 2, 4, 6, 8].map {
            patchColor(
                frame: frame,
                centerX: xLines[$0],
                centerY: y,
                xRadius: xStep * 0.28,
                yRadius: yStep * 0.28
            ).redFraction
        }
        return samples.reduce(0, +) / Double(samples.count)
    }

    private static func bestGrid(
        score: [Double],
        count: Int,
        startRange: ClosedRange<Int>,
        stepRange: ClosedRange<Int>
    ) -> (start: Int, step: Int, score: Double)? {
        guard !score.isEmpty, !startRange.isEmpty, !stepRange.isEmpty else {
            return nil
        }
        var best: (start: Int, step: Int, score: Double)?
        for start in startRange where start >= 0 {
            for step in stepRange where step > 4 {
                let last = start + (count - 1) * step
                guard last < score.count else { break }
                var total = 0.0
                for index in 0..<count {
                    let position = start + index * step
                    total += score[position]
                    if position > 0 { total += score[position - 1] }
                    if position + 1 < score.count { total += score[position + 1] }
                }
                if best == nil || total > best!.score {
                    best = (start, step, total)
                }
            }
        }
        return best
    }

    private static func squareSignatures(
        _ frame: JJVisualFrame,
        calibration: JJVisualCalibration
    ) -> [UInt64] {
        let xLines = calibration.xLines.map { $0 * Double(frame.width) }
        let yLines = calibration.yLines.map { $0 * Double(frame.height) }
        let xRadius = calibration.xStep * Double(frame.width) * 0.26
        let yRadius = calibration.yStep * Double(frame.height) * 0.26
        var signatures = [UInt64](repeating: 0xcbf29ce484222325, count: 90)
        for rank in 0..<10 {
            for file in 0..<9 {
                var hash = signatures[rank * 9 + file]
                for row in -2...2 {
                    for column in -2...2 {
                        let color = frame.rgbBilinear(
                            x: xLines[file] + Double(column) / 2 * xRadius,
                            y: yLines[rank] + Double(row) / 2 * yRadius
                        )
                        let red = UInt64(color.0 / 16)
                        let green = UInt64(color.1 / 16)
                        let blue = UInt64(color.2 / 16)
                        hash ^= red << 8 | green << 4 | blue
                        hash &*= 0x100000001b3
                    }
                }
                let boardRank = calibration.mirrored ? 9 - rank : rank
                let boardFile = calibration.mirrored ? 8 - file : file
                signatures[boardRank * 9 + boardFile] = hash
            }
        }
        return signatures
    }

    private static func combinedSignature(_ signatures: [UInt64]) -> UInt64 {
        var hash: UInt64 = 0xcbf29ce484222325
        for signature in signatures {
            hash ^= signature
            hash &*= 0x100000001b3
        }
        return hash
    }

    private static func isWarmPiece(_ red: Double, _ green: Double, _ blue: Double) -> Bool {
        red > 105 && red - green > 14 && green - blue > 12
    }

    private static func smoothed(_ values: [Int], radius: Int) -> [Int] {
        var prefix = [Int](repeating: 0, count: values.count + 1)
        for index in values.indices {
            prefix[index + 1] = prefix[index] + values[index]
        }
        return values.indices.map { index in
            let lower = max(0, index - radius)
            let upper = min(values.count, index + radius + 1)
            return prefix[upper] - prefix[lower]
        }
    }

    private static func bands(
        values: [Int],
        range: ClosedRange<Int>,
        threshold: Int,
        maximumGap: Int,
        minimumLength: Int
    ) -> [Range<Int>] {
        var result: [Range<Int>] = []
        var start: Int?
        var lastAbove: Int?
        for index in range {
            if values[index] >= threshold {
                if start == nil { start = index }
                lastAbove = index
            } else if let lastAbove, index - lastAbove > maximumGap {
                if lastAbove - (start ?? index) + 1 >= minimumLength {
                    result.append((start ?? index)..<(lastAbove + 1))
                }
                start = nil
            }
        }
        if let start, let lastAbove, lastAbove - start + 1 >= minimumLength {
            result.append(start..<(lastAbove + 1))
        }
        return result
    }

    private static func fitQuadratic(xs: [Double], ys: [Double]) -> (Double) -> Double {
        var matrix = Array(repeating: [Double](repeating: 0, count: 4), count: 3)
        for (x, y) in zip(xs, ys) {
            let powers = [1.0, x, x * x]
            for row in 0..<3 {
                for column in 0..<3 {
                    matrix[row][column] += powers[row] * powers[column]
                }
                matrix[row][3] += powers[row] * y
            }
        }
        for pivot in 0..<3 {
            let divisor = matrix[pivot][pivot]
            guard divisor != 0 else { return { $0 } }
            for column in pivot..<4 { matrix[pivot][column] /= divisor }
            for row in 0..<3 where row != pivot {
                let factor = matrix[row][pivot]
                for column in pivot..<4 {
                    matrix[row][column] -= factor * matrix[pivot][column]
                }
            }
        }
        let coefficients = (0..<3).map { matrix[$0][3] }
        return { x in coefficients[0] + coefficients[1] * x + coefficients[2] * x * x }
    }

    private static func standardBoard() -> [String?] {
        var board = [String?](repeating: nil, count: 90)
        for (file, code) in ["r", "h", "e", "a", "k", "a", "e", "h", "r"].enumerated() {
            board[file] = code
            board[81 + file] = code.uppercased()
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

    private static func positionHash(board: [String?], side: String) -> String {
        board.map { $0 ?? "." }.joined() + ":" + side
    }

    private static func square(_ iccs: String) -> Int? {
        let characters = Array(iccs)
        guard characters.count == 2,
              characters[0] >= "a", characters[0] <= "i",
              characters[1] >= "0", characters[1] <= "9" else {
            return nil
        }
        let file = Int(characters[0].asciiValue! - Character("a").asciiValue!)
        let rank = Int(characters[1].asciiValue! - Character("0").asciiValue!)
        return rank * 9 + file
    }

    private static func monotonicMilliseconds() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds / 1_000_000
    }
}

private extension JJVisualFrame {
    func withReadableCalibration(
        xLines: [Double],
        yLines: [Double],
        xStep: Double,
        yStep: Double,
        mirrored: Bool
    ) throws -> JJVisualCalibration {
        let board = Self.standardBoardForCalibration()
        var occupiedMatches = 0
        var emptyMatches = 0
        for rank in 0..<10 {
            for file in 0..<9 {
                let boardRank = mirrored ? 9 - rank : rank
                let boardFile = mirrored ? 8 - file : file
                let square = boardRank * 9 + boardFile
                let color = Self.patchColorForCalibration(
                    frame: self,
                    centerX: xLines[file],
                    centerY: yLines[rank],
                    xRadius: xStep * 0.28,
                    yRadius: yStep * 0.28
                )
                if let code = board[square] {
                    guard color.warmFraction >= 0.14 else { continue }
                    _ = code
                    occupiedMatches += 1
                } else if color.warmFraction < 0.10 {
                    emptyMatches += 1
                }
            }
        }
        guard occupiedMatches == 32, emptyMatches == 58 else {
            throw JJVisualBoardReaderError.standardBoardNotFound
        }
        return JJVisualCalibration(
            xLines: xLines.map { $0 / Double(width) },
            yLines: yLines.map { $0 / Double(height) },
            xStep: xStep / Double(width),
            yStep: yStep / Double(height),
            mirrored: mirrored,
            resetToStandardBoard: true
        )
    }

    private static func standardBoardForCalibration() -> [String?] {
        var board = [String?](repeating: nil, count: 90)
        for (file, code) in ["r", "h", "e", "a", "k", "a", "e", "h", "r"].enumerated() {
            board[file] = code
            board[81 + file] = code.uppercased()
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

    private static func patchColorForCalibration(
        frame: JJVisualFrame,
        centerX: Double,
        centerY: Double,
        xRadius: Double,
        yRadius: Double
    ) -> (warmFraction: Double, redFraction: Double) {
        var warm = 0
        var red = 0
        var total = 0
        for row in -3...3 {
            for column in -3...3 {
                if row * row + column * column > 10 { continue }
                let color = frame.rgbBilinear(
                    x: centerX + Double(column) / 3 * xRadius,
                    y: centerY + Double(row) / 3 * yRadius
                )
                total += 1
                if color.0 > 105, color.0 - color.1 > 14, color.1 - color.2 > 12 {
                    warm += 1
                }
                if color.0 > 145, color.0 - color.1 > 38 { red += 1 }
            }
        }
        return (Double(warm) / Double(total), Double(red) / Double(total))
    }

}
