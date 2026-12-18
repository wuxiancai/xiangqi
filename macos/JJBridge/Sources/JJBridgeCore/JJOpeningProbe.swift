import Foundation
@preconcurrency import ScreenCaptureKit

public enum JJOpeningProbe {
    public struct Result: Sendable {
        public let snapshot: BridgeSnapshot
        public let userSide: String
    }

    // Anchor each attempt to the original start. Inference time consumes
    // the same budget as window lookup and capture.
    static func sampleWindow<T: Sendable>(startingAt start: ContinuousClock.Instant, seconds: Int = 10,
                                          attempt: @escaping @Sendable (Int) async throws -> T?) async throws -> T? {
        let deadline = start + .seconds(seconds)
        let (results, output) = AsyncThrowingStream<T, Error>.makeStream()
        let samples = (0..<seconds).map { second in
            Task {
                let tick = start + .seconds(second)
                do {
                    try await Task.sleep(until: tick, clock: .continuous)
                    guard ContinuousClock.now < tick + .seconds(1) else { return }
                    if let result = try await attempt(second), !Task.isCancelled, ContinuousClock.now < deadline {
                        output.yield(result)
                    }
                } catch is CancellationError {
                    return
                } catch {
                    output.finish(throwing: error)
                }
            }
        }
        let timeout = Task {
            try await Task.sleep(until: deadline, clock: .continuous)
            output.finish()
        }
        defer {
            samples.forEach { $0.cancel() }
            timeout.cancel()
            output.finish()
        }
        for try await result in results { return result }
        return nil
    }

    public static func recognize(board: [String?], side: String, fallback: [String?]?, seconds: Int) async throws -> Result? {
        try await sampleWindow(startingAt: .now, seconds: seconds) { second in
            print("JJ_OPENING_SAMPLE second=\(second + 1)/\(seconds)")
            fflush(stdout)
            do {
                let window = try await JJVisualWindowCapture.findWindow("JJ象棋")
                let filter = SCContentFilter(desktopIndependentWindow: window)
                return try await confirm(board: board, side: side, fallback: fallback) {
                    try await JJVisualWindowCapture.captureImage(filter: filter)
                }
            } catch {
                fputs("JJ_OPENING_SAMPLE_REJECT \(error.localizedDescription)\n", stderr)
                return nil
            }
        }
    }

    static func confirm(board: [String?], side: String, fallback: [String?]?,
                        capture: () async throws -> CGImage) async throws -> Result? {
        let frame = try JJVisualFrame(cgImage: await capture())
        var reader = try JJVisualBoardReader(initialBoard: board, initialSideToMove: side)
        let candidate: BridgeSnapshot?
        do {
            candidate = try reader.ingest(frame)
        } catch {
            guard let fallback, fallback != board else { throw error }
            reader = try JJVisualBoardReader(initialBoard: fallback, initialSideToMove: "red")
            candidate = try reader.ingest(frame)
        }
        guard let candidate, let geometry = reader.geometry() else { return nil }

        // Preserve both independent full-board cross-checks. A new tick
        // starts from a fresh candidate if the opponent moves meanwhile.
        for _ in 0..<2 {
            try Task.checkCancellation()
            let image = try await capture()
            let captured = ContinuousClock.now
            _ = try reader.verifyCurrentPosition(JJVisualFrame(cgImage: image), expected: candidate)
            guard captured.duration(to: .now) <= .milliseconds(500) else { return nil }
        }
        return Result(snapshot: candidate, userSide: geometry.inferredJJUserSide)
    }
}
