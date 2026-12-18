import AppKit
import ApplicationServices
import Foundation
import JJBridgeCore

/// Read-only capture probe; only explicit --click-rematch enables one validated result-page click.
@MainActor
final class ProbeResult {
    var firstBoard: BridgeSnapshot?
    var errors = 0
    var snapshots = 0
}

@main
struct JJVisualProbe {
    static func argumentValue(after name: String, default defaultValue: String) -> String {
        guard let index = CommandLine.arguments.firstIndex(of: name),
              CommandLine.arguments.indices.contains(index + 1) else {
            return defaultValue
        }
        return CommandLine.arguments[index + 1]
    }

    static func main() async {
        _ = NSApplication.shared
        let checkPermissions = CommandLine.arguments.contains("--check-permissions")
        if checkPermissions {
            var missing = false
            if !JJVisualWindowCapture.hasScreenCapturePermission() {
                fputs("JJ_PROBE_ERROR=screen_capture_permission_missing\n", stderr)
                missing = true
            }
            if CommandLine.arguments.contains("--require-accessibility"), !JJAccessibilityPermission.isTrusted() {
                fputs("JJ_PROBE_ERROR=accessibility_permission_missing\n", stderr)
                missing = true
            }
            if CommandLine.arguments.contains("--require-automation") {
                let target = NSAppleEventDescriptor(bundleIdentifier: "com.apple.systemevents")
                // A status query only. Never request consent or send an event.
                var status = AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, false)
                if status == OSStatus(procNotFound),
                   let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.systemevents") {
                    // The API requires a running target. Start the system service
                    // without activating it, requesting consent, or sending an event.
                    let configuration = NSWorkspace.OpenConfiguration()
                    configuration.activates = false
                    configuration.addsToRecentItems = false
                    do {
                        _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
                        status = AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, false)
                    } catch {
                        fputs("JJ_PROBE_ERROR=automation_status_unavailable status=\(status)\n", stderr)
                        exit(3)
                    }
                }
                switch status {
                case noErr:
                    break
                case OSStatus(errAEEventNotPermitted), OSStatus(errAEEventWouldRequireUserConsent):
                    fputs("JJ_PROBE_ERROR=automation_permission_missing status=\(status)\n", stderr)
                    missing = true
                default:
                    fputs("JJ_PROBE_ERROR=automation_status_unavailable status=\(status)\n", stderr)
                    if !missing { exit(3) }
                }
            }
            if missing { exit(2) }
            print("JJ_PROBE_PERMISSIONS_OK")
            exit(0)
        }
        guard JJVisualWindowCapture.hasScreenCapturePermission() else {
            fputs("JJ_PROBE_ERROR=screen_capture_permission_missing\n", stderr)
            exit(2)
        }
        let result = ProbeResult()
        let sampleOpening = CommandLine.arguments.contains("--sample-opening")
        let durationValue = argumentValue(after: "--duration-seconds", default: sampleOpening ? "10" : "12")
        guard let duration = Int(durationValue), (5...120).contains(duration) else {
            fputs("JJ_PROBE_ERROR=duration_must_be_5_to_120_seconds\n", stderr)
            exit(2)
        }
        let initialSide = argumentValue(after: "--initial-side", default: "red")
        guard initialSide == "red" || initialSide == "black" else {
            fputs("JJ_PROBE_ERROR=initial_side_must_be_red_or_black\n", stderr)
            exit(2)
        }
        let initialBoardValue = argumentValue(after: "--initial-board", default: "")
        let initialBoard: [String?]?
        if initialBoardValue.isEmpty {
            guard !CommandLine.arguments.contains("--initial-side") else {
                fputs("JJ_PROBE_ERROR=initial_side_requires_initial_board\n", stderr)
                exit(2)
            }
            initialBoard = nil
        } else {
            let allowed = Set("rheakcpRHEAKCP.".map(String.init))
            let cells = Array(initialBoardValue).map(String.init)
            guard cells.count == 90, cells.allSatisfy({ allowed.contains($0) }) else {
                fputs("JJ_PROBE_ERROR=initial_board_must_be_90_piece_codes_or_dots\n", stderr)
                exit(2)
            }
            let parsed = cells.map { $0 == "." ? nil : $0 }
            do {
                try JJVisualBoardReader.validateRecognizedBoard(parsed)
            } catch {
                fputs("JJ_PROBE_ERROR=initial_board_invalid: \(error.localizedDescription)\n", stderr)
                exit(2)
            }
            initialBoard = parsed
        }
        if CommandLine.arguments.contains("--click-rematch") {
            guard let initialBoard else {
                fputs("JJ_PROBE_ERROR=rematch_requires_initial_board\n", stderr)
                exit(2)
            }
            do {
                let driver = ProcessInfo.processInfo.environment["JJ_INPUT_DRIVER"] ?? "applescript"
                guard driver == "applescript" || driver == "computer-use" else { exit(2) }
                let poster: any JJMouseEventPosting = driver == "applescript"
                    ? JJAppleScriptMousePoster() : JJComputerUseMousePoster()
                guard try await JJRematchDetector.clickConfirmedButton(using: poster, verifyOpening: {
                    guard let result = try await JJOpeningProbe.recognize(board: initialBoard, side: initialSide,
                        fallback: nil, seconds: 2) else { return false }
                    let snapshot = result.snapshot
                    if snapshot.board == initialBoard { return snapshot.sideToMove == initialSide }
                    let nextSide = initialSide == "red" ? "black" : "red"
                    return snapshot.sideToMove == nextSide && JJXiangqiRules.inferSingleMove(from: initialBoard,
                        to: snapshot.board, side: initialSide) != nil
                }) else {
                    fputs("JJ_REMATCH_TRANSITION_READ_ONLY opening_already_visible_or_window_changed\n", stderr)
                    exit(4)
                }
                print("JJ_REMATCH_CLICKED")
                exit(0)
            } catch {
                fputs("JJ_REMATCH_CLICK_FAILED \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }
        if sampleOpening, let initialBoard {
            // A stalled capture or native inference must not extend the sampling window.
            DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(duration)) {
                fputs("JJ_OPENING_TIMEOUT seconds=\(duration)\n", stderr)
                _exit(3)
            }
            let fallbackText = argumentValue(after: "--fallback-opening", default: "")
            let fallback = fallbackText.isEmpty ? nil : fallbackText.map { $0 == "." ? nil : String($0) }
            do {
                guard let result = try await JJOpeningProbe.recognize(board: initialBoard, side: initialSide, fallback: fallback, seconds: duration)
                else { exit(3) }
                let verified = result.snapshot
                print("JJ_PROBE_PREFLIGHT_OK hash=\(verified.boardHash)")
                print("JJ_PROBE_CONFIRMED board=\(verified.board.map { $0 ?? "." }.joined()) sideToMove=\(verified.sideToMove) jjUserSide=\(result.userSide) hash=\(verified.boardHash)")
                exit(0)
            } catch {
                fputs("JJ_OPENING_FAILED \(error.localizedDescription)\n", stderr)
                exit(3)
            }
        }
        print("JJ_PROBE_SEED enabled=\(initialBoard != nil) sideToMove=\(initialSide) pieces=\(initialBoard?.compactMap { $0 }.count ?? 0)")
        fflush(stdout)
        let capture = JJVisualWindowCapture(
            framesPerSecond: 15,
            stabilityFrames: 8,
            initialBoard: initialBoard,
            initialSideToMove: initialSide,
            diagnosticSampleEveryFrames: 15,
            onSnapshot: { snapshots in
                guard !snapshots.isEmpty else { return }
                Task { @MainActor in
                    result.firstBoard = result.firstBoard ?? snapshots.first
                    result.snapshots += snapshots.count
                }
                for item in snapshots {
                    print("JJ_PROBE_SNAPSHOT side=\(item.sideToMove) board=\(item.board.map { $0 ?? "." }.joined()) hash=\(item.boardHash) pieces=\(item.board.compactMap { $0 }.count)")
                    fflush(stdout)
                }
            },
            onDiagnostic: { message in
                print(message)
                fflush(stdout)
            },
            onError: { error in
                Task { @MainActor in result.errors += 1 }
                fputs("JJ_PROBE_ERROR=\(error.localizedDescription)\n", stderr)
            }
        )
        do {
            try await capture.start(windowTitle: "JJ象棋")
            print("JJ_PROBE_CAPTURE_STARTED input=disabled mouse=disabled seeded=\(initialBoard != nil) durationSeconds=\(duration)")
            fflush(stdout)
            // The capture reader already requires multiple stable frames before
            // publishing a board. Do not waste the full probe window after that
            // board has appeared: independently verify a fresh full-board frame
            // immediately, while retaining the original duration as a hard
            // timeout for slow or animated JJ windows.
            let probeStartedAt = DispatchTime.now().uptimeNanoseconds
            let deadline = ContinuousClock.now + .seconds(duration)
            var verifiedBoard: BridgeSnapshot?
            var lastAttemptedHash: String?
            var lastAttemptAt: ContinuousClock.Instant?
            var lastVerificationError: String?

            while ContinuousClock.now < deadline {
                // Keep one in-stream diagnostic sample in addition to the
                // independent fresh-frame preflight before accepting success.
                if verifiedBoard != nil, capture.status().diagnosticSamples > 0 {
                    break
                }

                let candidate = await MainActor.run { result.firstBoard }
                if verifiedBoard == nil, let candidate {
                    let shouldRetry = lastAttemptedHash != candidate.boardHash
                        || lastAttemptAt.map { $0.duration(to: .now) >= .milliseconds(500) } ?? true
                    if shouldRetry {
                        lastAttemptedHash = candidate.boardHash
                        lastAttemptAt = .now
                        do {
                            verifiedBoard = try await capture.verifyCurrentPosition(
                                expected: candidate,
                                maximumAgeMilliseconds: 500
                            )
                        } catch {
                            lastVerificationError = error.localizedDescription
                            let elapsedMs = (DispatchTime.now().uptimeNanoseconds - probeStartedAt) / 1_000_000
                            fputs("JJ_PROBE_VERIFY_RETRY elapsedMs=\(elapsedMs) reason=\(error.localizedDescription)\n", stderr)
                        }
                    }
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            let status = capture.status()
            if verifiedBoard != nil, status.diagnosticSamples == 0 {
                verifiedBoard = nil
                lastVerificationError = "未取得独立的视频流诊断样本"
            }
            let confidences = status.pieceRecognitionDiagnostics.compactMap { diagnostic -> Double? in
                guard let marker = diagnostic.range(of: "confidence=") else { return nil }
                let suffix = diagnostic[marker.upperBound...]
                let value = suffix.prefix { $0.isNumber || $0 == "." }
                return Double(value)
            }
            let minConfidence = confidences.min().map { String(format: "%.4f", $0) } ?? "unavailable"
            let mirrored = status.geometry.map { String($0.mirrored) } ?? "unavailable"
            let inferredSide = status.geometry?.inferredJJUserSide ?? "unavailable"
            if let geometry = status.geometry,
               ProcessInfo.processInfo.environment["JJ_VISUAL_DEBUG"] == "1" {
                print("JJ_PROBE_GEOMETRY xLines=\(geometry.normalizedXLines.map { String(format: "%.6f", $0) }.joined(separator: ",")) yLines=\(geometry.normalizedYLines.map { String(format: "%.6f", $0) }.joined(separator: ",")) mirrored=\(geometry.mirrored)")
            }
            if let inferredMapping = try? ChessSideMapping(jjUserSide: inferredSide) {
                print("JJ_PROBE_INFERRED_MAPPING jjUserSide=\(inferredMapping.jjUserSide) chessUserSide=\(inferredMapping.chessUserSide) chessAISide=\(inferredMapping.chessAISide)")
            }
            print("JJ_PROBE_RESULT frames=\(status.frames) snapshots=\(status.emittedStates) diagnosticSamples=\(status.diagnosticSamples) diagnosticFailures=\(status.diagnosticFailures) lastFrameMs=\(String(format: "%.1f", status.lastFrameMilliseconds)) pieceDiagnostics=\(status.pieceRecognitionDiagnostics.count) minConfidence=\(minConfidence) mirrored=\(mirrored) jjUserSide=\(inferredSide) windowID=\(status.windowID)")
            for diagnostic in status.pieceRecognitionDiagnostics where diagnostic.contains("accepted=false") {
                print("JJ_PROBE_FINAL_REJECT \(diagnostic)")
            }
            if ProcessInfo.processInfo.environment["JJ_VISUAL_DEBUG"] == "1" {
                for diagnostic in status.pieceRecognitionDiagnostics where ["b2", "d2", "h2", "b3", "d3", "b7", "h7"].contains(where: { diagnostic.hasPrefix("\($0){") }) {
                    print("JJ_PROBE_PIECE \(diagnostic)")
                }
            }
            if let verified = verifiedBoard {
                let elapsedMs = (DispatchTime.now().uptimeNanoseconds - probeStartedAt) / 1_000_000
                print("JJ_PROBE_EARLY_CONFIRM elapsedMs=\(elapsedMs)")
                print("JJ_PROBE_PREFLIGHT_OK hash=\(verified.boardHash)")
                print("JJ_PROBE_CONFIRMED board=\(verified.board.map { $0 ?? "." }.joined()) sideToMove=\(verified.sideToMove) jjUserSide=\(inferredSide) hash=\(verified.boardHash)")
            } else {
                if let lastVerificationError {
                    fputs("JJ_PROBE_NO_CONFIRMED_BOARD reason=\(lastVerificationError)\n", stderr)
                } else {
                    fputs("JJ_PROBE_NO_CONFIRMED_BOARD\n", stderr)
                }
            }
            await capture.stop()
            if verifiedBoard == nil || status.diagnosticFailures > 0 || inferredSide == "unavailable" {
                fputs("JJ_PROBE_UNSAFE_SIDE_INFERENCE\n", stderr)
                exit(3)
            }
        } catch {
            fputs("JJ_PROBE_FATAL=\(error.localizedDescription)\n", stderr)
            await capture.stop()
            exit(1)
        }
    }
}
