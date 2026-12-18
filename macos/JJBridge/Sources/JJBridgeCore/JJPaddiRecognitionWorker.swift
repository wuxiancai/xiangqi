import Foundation

private struct JJPaddiWorkerResponse: Decodable {
    let ok: Bool
    let pieces: String?
    let confidence: [Double]?
    let elapsedMs: Double?
    let decodeMs: Double?
    let preprocessMs: Double?
    let inferenceMs: Double?
    let providers: [String]?
    let error: String?
}

struct JJPaddiRecognitionResult {
    let board: [String?]
    let diagnostics: [String]
    let uncertainSquares: [Int]
    let classes: String
}

/// Persistent, isolated ONNX Runtime worker using PaddiChess's MIT model.
/// A single worker owns the model session; a failed process is discarded and
/// never produces a partial board that could authorize a move.
final class JJPaddiRecognitionWorker: @unchecked Sendable {
    static let shared = JJPaddiRecognitionWorker()
    static let minimumPieceConfidence = 0.80
    static let minimumEmptyConfidence = 0.78

    static func accepts(rawClass: String, confidence: Double) -> Bool {
        guard confidence.isFinite, rawClass != "x" else { return false }
        let floor = rawClass == "." ? minimumEmptyConfidence : minimumPieceConfidence
        return confidence >= floor
    }

    private let lock = NSLock()
    private var process: Process?
    private var input: FileHandle?
    private var output: FileHandle?

    private init() {}

    deinit { terminateWorker() }

    func shutdown() {
        lock.lock()
        defer { lock.unlock() }
        terminateWorker()
    }

    func recognize(
        frame: JJVisualFrame,
        xLines: [Double],
        yLines: [Double],
        redAtTop: Bool
    ) throws -> JJPaddiRecognitionResult {
        let first = try classify(frame: frame, xLines: xLines, yLines: yLines, redAtTop: redAtTop)
        guard first.uncertainSquares.count == 1, let square = first.uncertainSquares.first,
              "KABNRCPkabnrcp".contains(Array(first.classes)[square]) else { return first }
        // JJ draws pieces above the intersection and decorates the last move.
        // Cross-check a slightly shifted crop without changing the click grid.
        let offset = (yLines[9] - yLines[0]) / 90
        let second = try classify(frame: frame, xLines: xLines, yLines: yLines.map { $0 + offset }, redAtTop: redAtTop)
        guard second.uncertainSquares.isEmpty, first.classes == second.classes else { return first }
        return second
    }

    private func classify(frame: JJVisualFrame, xLines: [Double], yLines: [Double],
                          redAtTop: Bool) throws -> JJPaddiRecognitionResult {
        let debug = ProcessInfo.processInfo.environment["JJ_VISUAL_DEBUG"] == "1"
        let started = DispatchTime.now().uptimeNanoseconds / 1_000_000
        lock.lock()
        let acquired = DispatchTime.now().uptimeNanoseconds / 1_000_000
        var stage = "validate"
        defer {
            lock.unlock()
            if debug {
                fputs("JJ_PADDI_CALL stage=\(stage) lockMs=\(acquired - started) totalMs=\(DispatchTime.now().uptimeNanoseconds / 1_000_000 - started)\n", stderr)
            }
        }

        guard xLines.count == 9, yLines.count == 10 else {
            throw JJVisualBoardReaderError.lowConfidenceDiagnostic("paddiRecognition=invalidGrid")
        }
        stage = "ensureWorker"
        let wasRunning = process?.isRunning == true
        try ensureWorker()
        let ready = DispatchTime.now().uptimeNanoseconds / 1_000_000

        stage = "encodeFrame"
        let pixels = frame.copyBGRAData()
        let header: [String: Any] = [
            "width": frame.width,
            "height": frame.height,
            "rowBytes": frame.bytesPerRow,
            "xLines": xLines.map { $0 * Double(frame.width) },
            "yLines": yLines.map { $0 * Double(frame.height) },
            "redAtTop": redAtTop,
        ]
        let headerData = try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])
        guard headerData.count <= 64 * 1024, pixels.count <= 64 * 1024 * 1024 else {
            throw JJVisualBoardReaderError.lowConfidenceDiagnostic("paddiRecognition=frameTooLarge")
        }

        let response: JJPaddiWorkerResponse
        do {
            stage = "pipeWrite"
            var length = UInt32(headerData.count).bigEndian
            var prefix = Data(bytes: &length, count: MemoryLayout<UInt32>.size)
            prefix.append(headerData)
            try input?.write(contentsOf: prefix)
            try input?.write(contentsOf: pixels)
            let sent = DispatchTime.now().uptimeNanoseconds / 1_000_000

            stage = "pipeRead"
            let responseLengthData = try readExactly(4)
            let responseLength = responseLengthData.withUnsafeBytes {
                UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))
            }
            guard responseLength > 0, responseLength <= 1024 * 1024 else {
                throw JJVisualBoardReaderError.lowConfidenceDiagnostic("paddiRecognition=invalidResponseLength")
            }
            let responseData = try readExactly(Int(responseLength))
            let received = DispatchTime.now().uptimeNanoseconds / 1_000_000
            response = try JSONDecoder().decode(JJPaddiWorkerResponse.self, from: responseData)
            if debug {
                fputs("JJ_PADDI_TRANSPORT reusedWorker=\(wasRunning) lockMs=\(acquired - started) ensureMs=\(ready - acquired) encodeAndWriteMs=\(sent - ready) readMs=\(received - sent) workerElapsedMs=\(response.elapsedMs ?? -1) bytes=\(pixels.count)\n", stderr)
            }
        } catch {
            // Protocol/process failures invalidate the worker. A low-confidence
            // square below is a valid model response and must not force ONNX
            // model reload on every subsequent video frame.
            terminateWorker()
            throw error
        }

        stage = "validateResponse"
        guard response.ok,
              let pieces = response.pieces,
              let confidence = response.confidence,
              pieces.count == 90,
              confidence.count == 90 else {
            terminateWorker()
            throw JJVisualBoardReaderError.lowConfidenceDiagnostic(
                "paddiRecognition=workerRejected error=\(response.error ?? "invalid_response")"
            )
        }

        let classes = Array(pieces)
        var board = [String?](repeating: nil, count: 90)
        var uncertainSquares: [Int] = []
        var diagnostics: [String] = []
        for index in 0..<90 {
            let value = confidence[index]
            let raw = classes[index]
            let coordinate = Self.coordinate(index)
            guard Self.accepts(rawClass: String(raw), confidence: value) else {
                let threshold = raw == "." ? Self.minimumEmptyConfidence : Self.minimumPieceConfidence
                let detail = "\(coordinate){class=\(raw),confidence=\(String(format: "%.4f", value)),threshold=\(String(format: "%.2f", threshold)),accepted=false}"
                diagnostics.append(detail)
                uncertainSquares.append(index)
                continue
            }
            switch raw {
            case ".": board[index] = nil
            case "N": board[index] = "H"
            case "n": board[index] = "h"
            case "B": board[index] = "E"
            case "b": board[index] = "e"
            case "K", "A", "R", "C", "P", "k", "a", "r", "c", "p":
                board[index] = String(raw)
            default:
                let detail = "\(coordinate){unsupportedClass=\(raw),confidence=\(String(format: "%.4f", value)),accepted=false}"
                diagnostics.append(detail)
                uncertainSquares.append(index)
            }
            if diagnostics.last?.hasPrefix("\(coordinate){") != true {
                let temporalConsensus = raw == "." && value < Self.minimumPieceConfidence
                diagnostics.append(
                    "\(coordinate){class=\(raw),piece=\(board[index] ?? "."),confidence=\(String(format: "%.4f", value)),accepted=true\(temporalConsensus ? ",requiresTemporalConsensus=true" : "")}"
                )
            }
        }
        if uncertainSquares.isEmpty { try JJVisualBoardReader.validateRecognizedBoard(board) }
        stage = "complete"
        if debug {
            fputs("JJ_PADDI_RECOGNITION providers=\(response.providers ?? []) elapsedMs=\(response.elapsedMs ?? -1) decodeMs=\(response.decodeMs ?? -1) preprocessMs=\(response.preprocessMs ?? -1) inferenceMs=\(response.inferenceMs ?? -1) minConfidence=\(String(format: "%.4f", confidence.min() ?? 0))\n", stderr)
        }
        return JJPaddiRecognitionResult(
            board: board,
            diagnostics: diagnostics,
            uncertainSquares: uncertainSquares, classes: pieces
        )
    }

    private func ensureWorker() throws {
        if let process, process.isRunning { return }
        terminateWorker()

        guard let model = Bundle.module.url(
            forResource: "xiangqi-nano-v3",
            withExtension: "onnx"
        ), let script = Bundle.module.url(
            forResource: "worker",
            withExtension: "py"
        ) else {
            throw JJVisualBoardReaderError.lowConfidenceDiagnostic("paddiRecognition=packagedResourcesMissing")
        }
        let executable = Bundle.module.url(
            forResource: "paddi-recognizer",
            withExtension: nil
        )
        let child = Process()
        let useCoreML = ProcessInfo.processInfo.environment["JJ_PADDI_USE_COREML"] == "1"
        if let executable, FileManager.default.isExecutableFile(atPath: executable.path) {
            child.executableURL = executable
            child.arguments = ["--model", model.path] + (useCoreML ? ["--coreml"] : [])
        } else {
            let python = ProcessInfo.processInfo.environment["JJ_PADDICHESS_PYTHON"]
                ?? ["/opt/homebrew/bin/python3.12", "/usr/local/bin/python3.12"].first(where: FileManager.default.isExecutableFile(atPath:))
                ?? "/usr/bin/env"
            child.executableURL = URL(fileURLWithPath: python)
            let coreMLArguments = useCoreML ? ["--coreml"] : []
            if python == "/usr/bin/env" { child.arguments = ["python3.12", script.path, "--model", model.path] + coreMLArguments }
            else { child.arguments = [script.path, "--model", model.path] + coreMLArguments }
        }
        let stdin = Pipe()
        let stdout = Pipe()
        child.standardInput = stdin
        child.standardOutput = stdout
        child.standardError = FileHandle.standardError
        child.environment = ProcessInfo.processInfo.environment.merging([
            "PYTHONUNBUFFERED": "1",
            "OMP_NUM_THREADS": "2",
            "OPENBLAS_NUM_THREADS": "1",
        ]) { _, new in new }
        do {
            try child.run()
        } catch {
            throw JJVisualBoardReaderError.lowConfidenceDiagnostic("paddiRecognition=workerLaunchFailed \(error.localizedDescription)")
        }
        process = child
        input = stdin.fileHandleForWriting
        output = stdout.fileHandleForReading
    }

    private func readExactly(_ count: Int) throws -> Data {
        guard let output else { throw JJVisualBoardReaderError.lowConfidenceDiagnostic("paddiRecognition=workerOutputUnavailable") }
        var result = Data()
        while result.count < count {
            guard let part = try output.read(upToCount: count - result.count), !part.isEmpty else {
                throw JJVisualBoardReaderError.lowConfidenceDiagnostic("paddiRecognition=workerClosedPipe")
            }
            result.append(part)
        }
        return result
    }

    private func terminateWorker() {
        try? input?.close()
        try? output?.close()
        input = nil
        output = nil
        if let process, process.isRunning {
            process.waitUntilExit()
            if process.isRunning { process.terminate() }
        }
        process = nil
    }

    private static func coordinate(_ index: Int) -> String {
        "\(UnicodeScalar(97 + index % 9).map(String.init) ?? "?")\(index / 9)"
    }
}
