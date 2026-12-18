import Foundation
import ImageIO
import Testing
@testable import JJBridgeCore

private actor SampleLog {
    var seconds: [Int] = []
    func record(_ second: Int) { seconds.append(second) }
}

@Test func openingSamplesEverySecondEvenWhenTheFirstReadIsSlow() async throws {
    let log = SampleLog()
    let start = ContinuousClock.now
    let value = try await JJOpeningProbe.sampleWindow(startingAt: start) { second -> Int? in
        await log.record(second)
        if second == 0 { try await Task.sleep(for: .seconds(5)) }
        return second == 2 ? second : nil
    }
    #expect(value == 2)
    #expect(await log.seconds == [0, 1, 2])
    #expect(start.duration(to: .now) < .seconds(3))
}

@Test func unconfirmedOpeningGetsExactlyTenTimedAttempts() async throws {
    let log = SampleLog()
    let start = ContinuousClock.now
    let value = try await JJOpeningProbe.sampleWindow(startingAt: start) { second -> Int? in
        await log.record(second)
        let elapsed = start.duration(to: .now)
        #expect(elapsed >= .seconds(second) && elapsed < .seconds(second + 1))
        return nil
    }
    #expect(value == nil)
    #expect(await log.seconds == Array(0..<10))
    #expect(start.duration(to: .now) < .seconds(11))
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["JJ_VISUAL_FIXTURE"] != nil))
func timedOpeningSamplerRecognizesRecordedBoard() async throws {
    let path = try #require(ProcessInfo.processInfo.environment["JJ_VISUAL_FIXTURE"])
    let source = try #require(CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    let board = "rheakaehr..........c.....c.p.p.p.p.p..................P.P.P.P.P.C.....C..........RHEAKAEHR".map {
        $0 == "." ? nil : String($0)
    }
    let result = try await JJOpeningProbe.sampleWindow(startingAt: .now) { _ in
        try? await JJOpeningProbe.confirm(board: board, side: "red", fallback: nil) { image }
    }
    let confirmed = try #require(result)
    #expect(confirmed.snapshot.board == board)
    #expect(confirmed.snapshot.sideToMove == "red")
}

@Test func rematchRecognizesRecordedOpeningAfterFifteenSecondsOfAnimation() async throws {
    let url = try #require(Bundle.module.url(forResource: "rematch-next", withExtension: "jpg", subdirectory: "Fixtures"))
    let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    let board = "rheakaehr..........c.....c.p.p.p.p.p..................P.P.P.P.P.C.....C..........RHEAKAEHR".map {
        $0 == "." ? nil : String($0)
    }
    let log = SampleLog()
    let result = try await JJOpeningProbe.sampleWindow(startingAt: .now, seconds: 20) { second -> JJOpeningProbe.Result? in
        await log.record(second)
        guard second >= 15 else { return nil }
        return try await JJOpeningProbe.confirm(board: board, side: "red", fallback: nil) { image }
    }
    #expect(Array(await log.seconds.prefix(16)) == Array(0...15))
    #expect(result?.snapshot.board == board)
    #expect(result?.userSide == "red")
}

@Test func resignationRematchRecognizesBlackFacingAdvancedRedPawn() async throws {
    let url = try #require(Bundle.module.url(forResource: "resignation-first-pawn", withExtension: "png", subdirectory: "Fixtures"))
    let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    let board = "rheakaehr..........c.....c.p.p.p.p.p..................P.P.P.P.P.C.....C..........RHEAKAEHR".map { $0 == "." ? nil : String($0) }
    var expected = board
    expected[56] = nil
    expected[47] = "P"
    let result = try await JJOpeningProbe.confirm(board: board, side: "red", fallback: nil) { image }
    #expect(result?.snapshot.board == expected)
    #expect(result?.snapshot.sideToMove == "black")
    #expect(result?.userSide == "black")
}
