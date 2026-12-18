import CoreGraphics
import CoreText
import Foundation
import ImageIO
import Testing
@testable import JJBridgeCore

private func fixture(buttonAt rect: CGRect?, protection: Bool = false, hiddenTitle: Bool = false,
                     dimmed: Bool = false, duplicateGlyph: Bool = false) throws -> CGImage {
    let url = try #require(Bundle.module.url(forResource: "rematch-button", withExtension: "jpg", subdirectory: "Fixtures"))
    let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
    let button = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    let context = try #require(CGContext(data: nil, width: 538, height: 1001, bitsPerComponent: 8,
        bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(red: 0.18, green: 0.21, blue: 0.27, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 538, height: 1001))
    if let rect { context.draw(button, in: rect) }
    if dimmed {
        context.setFillColor(red: 0, green: 0, blue: 0, alpha: 0.43)
        context.fill(CGRect(x: 0, y: 0, width: 538, height: 1001))
    }
    if protection || hiddenTitle {
        let strip = try #require(Bundle.module.url(forResource: "rank-protection-strip", withExtension: "png", subdirectory: "Fixtures"))
        let source = try #require(CGImageSourceCreateWithURL(strip as CFURL, nil))
        let title = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        if hiddenTitle {
            let glyph = try #require(title.cropping(to: CGRect(x: 452, y: 0, width: 49, height: 78)))
            context.draw(glyph, in: CGRect(x: 452, y: 593, width: 49, height: 78))
            if duplicateGlyph { context.draw(glyph, in: CGRect(x: 452, y: 505, width: 49, height: 78)) }
        } else {
            context.draw(title, in: CGRect(x: 0, y: 591, width: 538, height: 80))
        }
    }
    return try #require(context.makeImage())
}

@Test func rematchRecognizesActualScreenshotButtonAndRejectsWrongRegion() throws {
    // Exact button crop supplied by the user; player names and board excluded.
    let image = try fixture(buttonAt: CGRect(x: 157, y: 83, width: 223, height: 77))
    let point = try #require(try JJRematchDetector.buttonCenter(in: image))
    #expect(abs(point.x - 0.5) < 0.08)
    #expect(abs(point.y - 0.88) < 0.04)
    let noButton = try fixture(buttonAt: nil)
    #expect(try JJRematchDetector.buttonCenter(in: noButton) == nil)
    let wrongRegion = try fixture(buttonAt: CGRect(x: 157, y: 700, width: 223, height: 77))
    #expect(try JJRematchDetector.buttonCenter(in: wrongRegion) == nil)
}

@Test func resultPageFencesOldMovesEvenWhileExistingMoveDrains() async {
    let budget = JJMoveExecutionBudget()
    #expect(await budget.beginMove())
    #expect(await budget.markResultScreen() == false)
    #expect(await budget.hasResultScreen())
    #expect(await budget.beginMove() == false)
    _ = await budget.finishMove(confirmed: false)
    #expect(await budget.markResultScreen())
    #expect(await budget.beginMove() == false)
}

private final class RematchClickRecorder: JJMouseEventPosting, @unchecked Sendable {
    private let lock = NSLock()
    private var recordedPoints: [CGPoint] = []
    func click(at point: CGPoint, target: JJMouseInputTarget) throws {
        lock.withLock { recordedPoints.append(point) }
    }
    var points: [CGPoint] { lock.withLock { recordedPoints } }
    var clicks: Int { points.count }
}

private actor RematchObservations {
    var values: [JJRematchDetector.Observation?]
    init(_ values: [JJRematchDetector.Observation?]) { self.values = values }
    func next() -> JJRematchDetector.Observation? {
        values.isEmpty ? nil : values.removeFirst()
    }
}

@Test func rematchClickRequiresTwoMatchingObservationsAndNeverRetriesClick() async throws {
    let target = JJMouseInputTarget(processID: 1, windowID: 1, applicationID: "com.tencent.xinWeChat",
        windowFrame: CGRect(x: 0, y: 0, width: 538, height: 1001))
    let button = JJRematchDetector.Observation(target: target, point: CGPoint(x: 269, y: 880))
    // Only positive read-only proof of opening can end a wait with no click.
    let alreadyPlaying = RematchObservations(Array(repeating: nil, count: 12) + [button, button])
    let skipped = RematchClickRecorder()
    #expect(try await JJRematchDetector.clickConfirmedButton(using: skipped, observeButton: { await alreadyPlaying.next() }, verifyOpening: { true }, pause: {}) == false)
    #expect(skipped.clicks == 0)
    let shifted = JJRematchDetector.Observation(target: target, point: CGPoint(x: 300, y: 880))
    let refused = RematchClickRecorder()
    let unstable = RematchObservations([button, shifted])
    #expect(try await JJRematchDetector.clickConfirmedButton(using: refused, observeButton: { await unstable.next() }, verifyOpening: { true }, pause: {}) == false)
    #expect(refused.clicks == 0)

    let accepted = RematchClickRecorder()
    let transitioned = RematchObservations([button, button, button, nil, nil])
    #expect(try await JJRematchDetector.clickConfirmedButton(using: accepted, observeButton: { await transitioned.next() }, verifyOpening: { true }, pause: {}))
    #expect(accepted.clicks == 1)

    var close = button
    close.control = .closeProtection
    let modal = RematchObservations([close, close, close, nil, nil, button, button, button, nil, nil])
    let controls = RematchClickRecorder()
    #expect(try await JJRematchDetector.clickConfirmedButton(using: controls, observeButton: { await modal.next() }, verifyOpening: { true }, pause: {}))
    #expect(controls.clicks == 2)

    let timedOut = RematchClickRecorder()
    let stuck = RematchObservations(Array(repeating: button, count: 50))
    await #expect(throws: CancellationError.self) {
        try await JJRematchDetector.clickConfirmedButton(using: timedOut, observeButton: {
            guard let observation = await stuck.next() else { throw CancellationError() }
            return observation
        }, pause: {})
    }
    #expect(timedOut.clicks == 1)
}

@Test func protectionCloseTakesPriorityOverVisibleRematch() throws {
    let image = try fixture(buttonAt: CGRect(x: 157, y: 83, width: 223, height: 77), protection: true)
    let point = try #require(try JJRematchDetector.buttonCenter(in: image))
    #expect(abs(point.x * 538 - 476) < 3)
    #expect(abs(point.y * 1001 - 370) < 3)
}


@Test func unnamedRematchMaskNeedsDimmedResultAndExactlyOneCloseGlyph() throws {
    let position = CGRect(x: 157, y: 83, width: 223, height: 77)
    let overlay = try fixture(buttonAt: position, hiddenTitle: true, dimmed: true)
    let close = try #require(try JJRematchDetector.buttonCenter(in: overlay))
    #expect(abs(close.x * 538 - 476) < 3)
    #expect(abs(close.y * 1001 - 370) < 3)
    let noResult = try fixture(buttonAt: nil, hiddenTitle: true, dimmed: true)
    #expect(try JJRematchDetector.buttonCenter(in: noResult) == nil)
    let namedWithoutResult = try fixture(buttonAt: nil, protection: true)
    #expect(try JJRematchDetector.buttonCenter(in: namedWithoutResult) == nil)
    let notDimmed = try fixture(buttonAt: position, hiddenTitle: true)
    #expect(try JJRematchDetector.buttonCenter(in: notDimmed) == nil)
    let noGlyph = try fixture(buttonAt: position, dimmed: true)
    #expect(try JJRematchDetector.buttonCenter(in: noGlyph) == nil)
    let ambiguous = try fixture(buttonAt: position, hiddenTitle: true, dimmed: true, duplicateGlyph: true)
    #expect(try JJRematchDetector.buttonCenter(in: ambiguous) == nil)
}

@Test func rematchTransitionNeverClicksAnUnexpectedSecondModal() async throws {
    let target = JJMouseInputTarget(processID: 1, windowID: 1, applicationID: "com.tencent.xinWeChat",
        windowFrame: CGRect(x: 0, y: 0, width: 538, height: 1001))
    let button = JJRematchDetector.Observation(target: target, point: CGPoint(x: 269, y: 880))
    let close = JJRematchDetector.Observation(target: target, point: CGPoint(x: 476, y: 370), control: .closeProtection)
    let shiftedClose = JJRematchDetector.Observation(target: target, point: CGPoint(x: 476, y: 400), control: .closeProtection)
    let controls = RematchClickRecorder()
    let sequence = RematchObservations([button, button, close, close, nil, nil])
    #expect(try await JJRematchDetector.clickConfirmedButton(using: controls, observeButton: { await sequence.next() },
        verifyOpening: { true }, pause: {}))
    #expect(controls.clicks == 1)
    let repeated = RematchClickRecorder()
    let repeatedMask = RematchObservations([close, close, shiftedClose, shiftedClose, button, button, nil, nil])
    #expect(try await JJRematchDetector.clickConfirmedButton(using: repeated, observeButton: { await repeatedMask.next() }, pause: {}) == false)
    #expect(repeated.clicks == 1)
}

private func quickUpgradeFixture() throws -> CGImage {
    // Actual JJ screenshot, retaining only the modal controls/copy and covered
    // replay button. The opponent's name, avatar, board and metadata are removed.
    let url = try #require(Bundle.module.url(forResource: "quick-upgrade-result", withExtension: "png", subdirectory: "Fixtures"))
    let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
    return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
}

private func redrawRematchFixture(_ image: CGImage, width: Int, erase: [CGRect] = [], brightReplay: Bool = false,
                                  foregroundMarks: [CGRect] = []) throws -> CGImage {
    let height = Int((Double(width) / Double(image.width) * Double(image.height)).rounded())
    let ctx = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    ctx.scaleBy(x: CGFloat(width) / CGFloat(image.width), y: CGFloat(height) / CGFloat(image.height))
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    ctx.setFillColor(red: 0.12, green: 0.12, blue: 0.12, alpha: 1)
    for r in erase { ctx.fill(CGRect(x: r.minX, y: CGFloat(image.height) - r.maxY, width: r.width, height: r.height)) }
    if brightReplay {
        // Reuse real button artwork at normal brightness to cover an opening
        // animation or future style whose underlying label is not dimmed.
        let replay = try fixture(buttonAt: CGRect(x: 157, y: 83, width: 223, height: 77))
        let crop = try #require(replay.cropping(to: CGRect(x: 157, y: 841, width: 223, height: 77)))
        ctx.draw(crop, in: CGRect(x: 247, y: 100, width: 388, height: 126))
    }
    ctx.setFillColor(red: 0.9, green: 0.8, blue: 0.4, alpha: 1)
    for r in foregroundMarks { ctx.fill(CGRect(x: r.minX, y: CGFloat(image.height) - r.maxY, width: r.width, height: r.height)) }
    return try #require(ctx.makeImage())
}

@Test(arguments: [882, 538, 441])
func quickUpgradeClickTargetsActualRoundXNotCoveredReplayOrGoldClaim(width: Int) throws {
    let image = try redrawRematchFixture(quickUpgradeFixture(), width: width)
    let point = try #require(try JJRematchDetector.buttonCenter(in: image))
    #expect(abs(point.x * 882 - 780) < 9)
    #expect(abs(point.y * 1656 - 622) < 9)
}

@Test func quickUpgradeWithoutVisibleXDoesNotFallThroughToReplay() throws {
    let input = try quickUpgradeFixture()
    for brightReplay in [false, true] {
        let image = try redrawRematchFixture(input, width: 882,
            erase: [CGRect(x: 735, y: 577, width: 91, height: 92)], brightReplay: brightReplay)
        #expect(try JJRematchDetector.buttonCenter(in: image) == nil)
    }
}

@Test func quickUpgradeCloseTakesPriorityEvenWhenTheCoveredReplayIsBright() throws {
    let image = try redrawRematchFixture(quickUpgradeFixture(), width: 538, brightReplay: true)
    let point = try #require(try JJRematchDetector.buttonCenter(in: image))
    #expect(abs(point.x * 882 - 780) < 9)
    #expect(abs(point.y * 1656 - 622) < 9)
}

@Test func quickUpgradeRecognizesCloseThenWaitsForClearReplayAtSameWindow() async throws {
    let target = JJMouseInputTarget(processID: 1, windowID: 1, applicationID: "com.tencent.xinWeChat",
        windowFrame: CGRect(x: 0, y: 0, width: 538, height: 1001))
    func observe(_ image: CGImage) throws -> JJRematchDetector.Observation {
        let selected = try #require(try JJRematchDetector.control(in: image))
        return .init(target: target,
            point: CGPoint(x: selected.point.x * target.windowFrame.width, y: selected.point.y * target.windowFrame.height),
            control: selected.kind, entryFee: selected.entryFee)
    }
    let close = try observe(quickUpgradeFixture())
    let unobstructed = try observe(fixture(buttonAt: CGRect(x: 157, y: 83, width: 223, height: 77)))
    #expect(close.control == .closeProtection)
    #expect(unobstructed.control == .rematch)

    let transition = RematchObservations([close, close, close,
        unobstructed, close, unobstructed, unobstructed, unobstructed, nil, nil])
    let clicks = RematchClickRecorder()
    let didTransition = try await JJRematchDetector.clickConfirmedButton(using: clicks,
        observeButton: {
            let next = await transition.next()
            let alreadyPosted = clicks.points
            if next?.control == .closeProtection { #expect(alreadyPosted.count <= 1) }
            return next
        }, verifyOpening: { true }, pause: {})
    #expect(didTransition)
    #expect(clicks.points == [close.point, unobstructed.point])

    let blocked = RematchObservations(Array(repeating: close, count: 50))
    let stalled = RematchClickRecorder()
    await #expect(throws: CancellationError.self) {
        try await JJRematchDetector.clickConfirmedButton(using: stalled, observeButton: {
            guard let observation = await blocked.next() else { throw CancellationError() }
            return observation
        }, pause: {})
    }
    #expect(stalled.points == [close.point])
}

@Test func rematchKeepsReadingPastOldLimitsAndPostsEachControlOnce() async throws {
    let target = JJMouseInputTarget(processID: 1, windowID: 1, applicationID: "com.tencent.xinWeChat",
        windowFrame: CGRect(x: 0, y: 0, width: 538, height: 1001))
    let close = JJRematchDetector.Observation(target: target, point: CGPoint(x: 476, y: 370), control: .closeProtection)
    let button = JJRematchDetector.Observation(target: target, point: CGPoint(x: 269, y: 880))
    let gap = Array<JJRematchDetector.Observation?>(repeating: nil, count: 50)
    let observations = RematchObservations(gap + [close, close] + gap + [button, button, nil, nil])
    let clicks = RematchClickRecorder()
    let transitioned = try await JJRematchDetector.clickConfirmedButton(using: clicks,
        observeButton: { await observations.next() }, verifyOpening: { clicks.points.contains(button.point) }, pause: {})
    #expect(transitioned)
    #expect(clicks.points == [close.point, button.point])
}

@Test func cancelledRematchNeverClicksEvenIfCaptureReturnsFreshResult() async throws {
    let target = JJMouseInputTarget(processID: 1, windowID: 1, applicationID: "com.tencent.xinWeChat",
        windowFrame: CGRect(x: 0, y: 0, width: 538, height: 1001))
    let button = JJRematchDetector.Observation(target: target, point: CGPoint(x: 269, y: 880))
    let clicks = RematchClickRecorder()
    let task = Task {
        try await JJRematchDetector.clickConfirmedButton(using: clicks,
            observeButton: {
                withUnsafeCurrentTask { $0?.cancel() }
                return button
            }, pause: {})
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(clicks.points.isEmpty)
}

private func settlementRewardFixture() throws -> CGImage {
    // Real JJ result overlay. Only title, medal, blank area and covered replay;
    // names, avatars and other window content are outside the test fixture.
    let url = try #require(Bundle.module.url(forResource: "settlement-reward-result", withExtension: "png", subdirectory: "Fixtures"))
    let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
    return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
}

@Test(arguments: [882, 538, 441])
func settlementRewardSelectsOnlyTheVerifiedBlankArea(width: Int) throws {
    let image = try redrawRematchFixture(settlementRewardFixture(), width: width)
    let selected = try #require(try JJRematchDetector.control(in: image))
    #expect(selected.kind == .dismissReward)
    #expect(abs(selected.point.x - 0.5) < 0.02)
    #expect((0.74...0.80).contains(selected.point.y))
}

@Test func settlementRewardRequiresVerifiedBlankAndDimmedReplay() throws {
    let input = try settlementRewardFixture()
    let bright = try redrawRematchFixture(input, width: 882, brightReplay: true)
    #expect(try JJRematchDetector.buttonCenter(in: bright) == nil)
    let unknownTitle = try redrawRematchFixture(input, width: 882,
        erase: [CGRect(x: 280, y: 566, width: 325, height: 86)])
    #expect(try JJRematchDetector.buttonCenter(in: unknownTitle) == nil)
    let obstructed = try redrawRematchFixture(input, width: 882,
        foregroundMarks: [CGRect(x: 441, y: 1220, width: 45, height: 100)])
    #expect(try JJRematchDetector.buttonCenter(in: obstructed) == nil)
}

@Test func settlementRewardReplayFollowsConfirmedDismissAndNeverDoubleTaps() async throws {
    let target = JJMouseInputTarget(processID: 1, windowID: 1, applicationID: "com.tencent.xinWeChat",
        windowFrame: CGRect(x: 0, y: 0, width: 538, height: 1001))
    func observation(_ image: CGImage) throws -> JJRematchDetector.Observation {
        let selected = try #require(try JJRematchDetector.control(in: image))
        return .init(target: target, point: CGPoint(x: selected.point.x * 538, y: selected.point.y * 1001),
                     control: selected.kind, entryFee: selected.entryFee)
    }
    let dismiss = try observation(settlementRewardFixture())
    let replay = try observation(fixture(buttonAt: CGRect(x: 157, y: 83, width: 223, height: 77)))
    #expect(dismiss.control == .dismissReward)
    #expect(replay.control == .rematch)

    let clicks = RematchClickRecorder()
    let waitingFrames = Array(repeating: Optional(dismiss), count: 40)
    let observations = RematchObservations(waitingFrames + [replay, dismiss, replay, replay, nil, nil])
    let transitioned = try await JJRematchDetector.clickConfirmedButton(using: clicks,
        observeButton: {
            let next = await observations.next()
            if next?.control == .dismissReward { #expect(clicks.points.count <= 1) }
            return next
        }, verifyOpening: { true }, pause: {})
    #expect(transitioned)
    #expect(clicks.points == [dismiss.point, replay.point])
}

@Test func settlementRewardDoesNotDependOnTheSpecificMedalName() throws {
    let image = try redrawRematchFixture(settlementRewardFixture(), width: 538,
        erase: [CGRect(x: 350, y: 825, width: 190, height: 63)])
    #expect(try JJRematchDetector.control(in: image)?.kind == .dismissReward)
}

private func freeLobbyFixture() throws -> CGImage {
    // Real JJ lobby: only its heading, entry/cost and nearby public UI.
    let url = try #require(Bundle.module.url(forResource: "free-lobby", withExtension: "png", subdirectory: "Fixtures"))
    let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
    return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
}

@Test(arguments: [882, 538, 441])
func recognizesOnlyTheFreeLobbyButtonInTheActualScreenshot(width: Int) throws {
    let frame = try redrawRematchFixture(freeLobbyFixture(), width: width)
    let action = try #require(try JJRematchDetector.control(in: frame))
    #expect(action.kind == .startEligibleGame)
    #expect(abs(action.point.x - 0.496) < 0.02)
    #expect(abs(action.point.y - 0.77) < 0.02)
}

@Test func lobbyNeedsItsOwnHeadingFreeLabelAndUnobstructedButton() throws {
    let original = try freeLobbyFixture()
    for obscured in [
        CGRect(x: 380, y: 16, width: 120, height: 55),  // Different window heading
        CGRect(x: 214, y: 1419, width: 155, height: 63), // Same CTA, not the validated ranked page
        CGRect(x: 399, y: 1306, width: 85, height: 39), // No explicit free price
        CGRect(x: 315, y: 1284, width: 43, height: 38), // Cover part of the gold button (text still readable)
    ] {
        let changed = try redrawRematchFixture(original, width: 882, erase: [obscured])
        #expect(try JJRematchDetector.buttonCenter(in: changed) == nil)
    }
}

@Test func lobbyRefusesPaidButtonAndCostDialogEvenIfFreeTextIsVisible() throws {
    let image = try freeLobbyFixture()
    for dialog in [false, true] {
        let ctx = try #require(CGContext(data: nil, width: 882, height: 1656, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: 882, height: 1656))
        let y: CGFloat = dialog ? 572 : 312
        ctx.setFillColor(red: 0.42, green: 0.23, blue: 0.05, alpha: 1)
        ctx.fill(CGRect(x: 366, y: y, width: 152, height: 35))
        let fee = NSAttributedString(string: dialog ? "支付金币" : "100金币", attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("PingFangSC-Semibold" as CFString, 26, nil),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1),
        ])
        ctx.textPosition = CGPoint(x: 382, y: y + 7)
        CTLineDraw(CTLineCreateWithAttributedString(fee), ctx)
        let paid = try #require(ctx.makeImage())
        #expect(try JJRematchDetector.control(in: paid) == nil)
    }
}

@Test(arguments: [false, true])
func delayedAutomaticDismissalCanReturnToFreeLobbyAndStartsOnlyOnce(clickedReplay: Bool) async throws {
    let target = JJMouseInputTarget(processID: 1, windowID: 1, applicationID: "com.tencent.xinWeChat",
        windowFrame: CGRect(x: 0, y: 0, width: 538, height: 1001))
    let replay = JJRematchDetector.Observation(target: target, point: CGPoint(x: 269, y: 880))
    let picked = try #require(try JJRematchDetector.control(in: freeLobbyFixture()))
    let lobby = JJRematchDetector.Observation(target: target,
        point: CGPoint(x: picked.point.x * 538, y: picked.point.y * 1001),
        control: picked.kind, entryFee: picked.entryFee)
    #expect(lobby.control == .startEligibleGame)
    let animated = Array<JJRematchDetector.Observation?>(repeating: nil, count: 90)
    let waiting = Array<JJRematchDetector.Observation?>(repeating: lobby, count: 55)
    let input = (clickedReplay ? [replay, replay] : []) + animated + waiting + [replay, replay, nil, nil]
    let read = RematchObservations(input)
    let posted = RematchClickRecorder()
    let began = try await JJRematchDetector.clickConfirmedButton(using: posted, observeButton: { await read.next() },
        verifyOpening: { posted.points.contains(lobby.point) }, pause: {})
    #expect(began)
    #expect(posted.points == (clickedReplay ? [replay.point, lobby.point] : [lobby.point]))
}

private func withFeeLabel(_ image: CGImage, text: String, region: CGRect, lobby: Bool) throws -> CGImage {
    let ctx = try #require(CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
        bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    let area = CGRect(x: region.minX, y: CGFloat(image.height) - region.maxY, width: region.width, height: region.height)
    if lobby {
        ctx.setFillColor(red: 0.91, green: 0.73, blue: 0.39, alpha: 1)
    } else {
        ctx.setFillColor(red: 0.16, green: 0.21, blue: 0.16, alpha: 1)
    }
    ctx.fill(area)
    let fee = NSAttributedString(string: text, attributes: [
        NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("PingFangSC-Semibold" as CFString,
            lobby ? 25 : 20, nil),
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: lobby ? 0.18 : 1, alpha: 1),
    ])
    let line = CTLineCreateWithAttributedString(fee)
    let span = CTLineGetTypographicBounds(line, nil, nil, nil)
    ctx.textPosition = CGPoint(x: area.midX - span / 2, y: area.minY + (lobby ? 10 : 9))
    CTLineDraw(line, ctx)
    return try #require(ctx.makeImage())
}

@Test func copperEntryAllowsVerifiedGameTokensInLobbyAndReplay() throws {
    let lobby = try withFeeLabel(freeLobbyFixture(), text: "500铜币",
        region: CGRect(x: 354, y: 1308, width: 174, height: 37), lobby: true)
    let result = try withFeeLabel(fixture(buttonAt: CGRect(x: 157, y: 83, width: 223, height: 77)), text: "入场费500铜币",
        region: CGRect(x: 177, y: 910, width: 184, height: 31), lobby: false)
    #expect(try JJRematchDetector.control(in: lobby)?.entryFee == .copper(500))
    #expect(try JJRematchDetector.control(in: result)?.entryFee == .copper(500))
}

@Test(arguments: ["¥5", "500金币", "500", "充值铜币", "铜币不足", "下注500铜币", "观看广告", "领取奖励"])
func copperEntryRejectsUnsafeOrAmbiguousFeesEvenAtReplay(label: String) throws {
    let lobby = try withFeeLabel(freeLobbyFixture(), text: label,
        region: CGRect(x: 354, y: 1308, width: 174, height: 37), lobby: true)
    let result = try withFeeLabel(fixture(buttonAt: CGRect(x: 157, y: 83, width: 223, height: 77)), text: label,
        region: CGRect(x: 177, y: 910, width: 184, height: 31), lobby: false)
    #expect(try JJRematchDetector.buttonCenter(in: lobby) == nil)
    #expect(try JJRematchDetector.buttonCenter(in: result) == nil)
}

@Test func copperEntryParsesTheWholeAmountAndNothingExceptExactFee() {
    #expect(JJRematchDetector.entryFee(from: "入場費：１，５００ 銅幣") == .copper(1500))
    #expect(JJRematchDetector.entryFee(from: "消耗500枚铜币") == .copper(500))
    #expect(JJRematchDetector.entryFee(from: "铜币×300") == .copper(300))
    #expect(JJRematchDetector.entryFee(from: "免費") == .free)
    for label in ["1,2铜币", "500.5铜币", "铜币余额500", "500铜币+5元", "下注500铜币", "购买500铜币", "消耗500"] {
        #expect(JJRematchDetector.entryFee(from: label) == nil)
    }
}

@Test func copperEntryBlocksInsufficientBalanceWithAStillVisibleValidPrice() throws {
    let lobby = try withFeeLabel(freeLobbyFixture(), text: "500铜币",
        region: CGRect(x: 354, y: 1308, width: 174, height: 37), lobby: true)
    let warning = try withFeeLabel(lobby, text: "余额不足",
        region: CGRect(x: 354, y: 810, width: 174, height: 37), lobby: true)
    #expect(try JJRematchDetector.control(in: warning) == nil)
}

@Test func copperEntryCannotCombineTwoFramesWithDifferentFees() async throws {
    let target = JJMouseInputTarget(processID: 1, windowID: 1, applicationID: "com.tencent.xinWeChat",
        windowFrame: CGRect(x: 0, y: 0, width: 538, height: 1001))
    let first = JJRematchDetector.Observation(target: target, point: CGPoint(x: 269, y: 770),
        control: .startEligibleGame, entryFee: .copper(500))
    var second = first
    second.entryFee = .copper(900)
    #expect(!first.agrees(with: second))
    let observations = RematchObservations([first, second])
    let recorder = RematchClickRecorder()
    let posted = try await JJRematchDetector.clickConfirmedButton(using: recorder,
        observeButton: { await observations.next() }, verifyOpening: { true }, pause: {})
    #expect(!posted)
    #expect(recorder.points.isEmpty)
}

@Test func copperEntryDoesNotTreatUnreadableFeeArtworkAsAnEmptyReplay() throws {
    let replay = try fixture(buttonAt: CGRect(x: 157, y: 83, width: 223, height: 77))
    let marked = try redrawRematchFixture(replay, width: 538,
        foregroundMarks: [CGRect(x: 250, y: 921, width: 6, height: 14),
                          CGRect(x: 264, y: 919, width: 8, height: 18),
                          CGRect(x: 280, y: 924, width: 6, height: 13)])
    #expect(try JJRematchDetector.control(in: marked) == nil)
}

@Test(arguments: [882, 538, 441])
func doubleMedalRewardRecognizesDecoratedHeadingAndOnlySelectsBlankArea(width: Int) throws {
    let url = try #require(Bundle.module.url(forResource: "settlement-double-medal", withExtension: "png", subdirectory: "Fixtures"))
    let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
    let full = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    let frame = try redrawRematchFixture(full, width: width)
    let action = try #require(try JJRematchDetector.control(in: frame))
    #expect(action.kind == .dismissReward)
    #expect(abs(action.point.x - 0.5) < 0.02)
    #expect((0.74...0.80).contains(action.point.y))
}

private final class DeferredRematchPoster: JJMouseEventPosting, @unchecked Sendable {
    private let lock = NSLock()
    private let uncertainAfterPost: Bool
    private var allAttempts: [CGPoint] = []
    private var allSent: [CGPoint] = []

    init(uncertainAfterPost: Bool = false) { self.uncertainAfterPost = uncertainAfterPost }
    func click(at point: CGPoint, target: JJMouseInputTarget) throws {
        try lock.withLock {
            allAttempts.append(point)
            if uncertainAfterPost {
                allSent.append(point)
                throw JJMouseInputError.backgroundDriverFailed("WeChat lost foreground during the mouse event")
            }
            if allAttempts.count == 1 { throw JJMouseInputError.foregroundUnavailableBeforeClick }
            allSent.append(point)
        }
    }
    var attempts: [CGPoint] { lock.withLock { allAttempts } }
    var sent: [CGPoint] { lock.withLock { allSent } }
}

private actor RematchFocusGate {
    private var checks = 0
    func foregroundAfterFiveFrames() -> Bool {
        checks += 1
        return checks > 5
    }
}

@Test(arguments: [false, true])
func rematchWaitsForForegroundAndFreshStillValidControl(dismissedWhileWaiting: Bool) async throws {
    let target = JJMouseInputTarget(processID: 1, windowID: 1, applicationID: "com.tencent.xinWeChat",
        windowFrame: CGRect(x: 0, y: 0, width: 538, height: 1001))
    let dismiss = JJRematchDetector.Observation(target: target, point: CGPoint(x: 269, y: 770), control: .dismissReward)
    let replay = JJRematchDetector.Observation(target: target, point: CGPoint(x: 269, y: 880))
    let later = Array(repeating: Optional(dismissedWhileWaiting ? replay : dismiss), count: 15)
    let frames = RematchObservations([dismiss, dismiss] + later + [replay, replay, nil, nil])
    let focus = RematchFocusGate()
    let driver = DeferredRematchPoster()
    let transitioned = try await JJRematchDetector.clickConfirmedButton(using: driver,
        observeButton: { await frames.next() }, verifyOpening: { true },
        targetIsFrontmost: { _ in
            let isFrontmost = await focus.foregroundAfterFiveFrames()
            if !isFrontmost { #expect(driver.sent.isEmpty) }
            return isFrontmost
        }, pause: {})
    #expect(transitioned)
    let expectedSent = dismissedWhileWaiting ? [replay.point] : [dismiss.point, replay.point]
    #expect(driver.attempts == [dismiss.point] + expectedSent)
    #expect(driver.sent == expectedSent)
}

@Test func rematchNeverRetriesAnEventThatMayAlreadyHaveBeenSent() async throws {
    let target = JJMouseInputTarget(processID: 1, windowID: 1, applicationID: "com.tencent.xinWeChat",
        windowFrame: CGRect(x: 0, y: 0, width: 538, height: 1001))
    let replay = JJRematchDetector.Observation(target: target, point: CGPoint(x: 269, y: 880))
    let frames = RematchObservations(Array(repeating: Optional(replay), count: 15))
    let driver = DeferredRematchPoster(uncertainAfterPost: true)
    await #expect(throws: JJMouseInputError.backgroundDriverFailed("WeChat lost foreground during the mouse event")) {
        try await JJRematchDetector.clickConfirmedButton(using: driver, observeButton: { await frames.next() }, pause: {})
    }
    #expect(driver.attempts == [replay.point])
    #expect(driver.sent == [replay.point])
}

private func endedMatchFixture() throws -> CGImage {
    // JJ's actual end-return dialog with only the popup and replay control retained.
    let url = try #require(Bundle.module.url(forResource: "match-ended-return", withExtension: "png", subdirectory: "Fixtures"))
    let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
    return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
}

@Test(arguments: [882, 538, 441])
func matchEndedDialogSelectsConfirmInsteadOfTheBrightReplayBelow(width: Int) throws {
    let frame = try redrawRematchFixture(endedMatchFixture(), width: width)
    let point = try #require(try JJRematchDetector.buttonCenter(in: frame))
    #expect(abs(point.x - 0.496) <= 0.02)
    #expect(abs(point.y - 0.578) <= 0.025)
}

@Test func matchEndedDialogRefusesAnUnknownConfirmationOrObstructedControl() throws {
    let frame = try endedMatchFixture()
    let unknown = try redrawRematchFixture(frame, width: 882,
        erase: [CGRect(x: 150, y: 747, width: 560, height: 131)])
    #expect(try JJRematchDetector.control(in: unknown) == nil)
    let buttonCovered = try redrawRematchFixture(frame, width: 882,
        erase: [CGRect(x: 360, y: 937, width: 31, height: 42)])
    #expect(try JJRematchDetector.control(in: buttonCovered) == nil)
    let payment = try withFeeLabel(frame, text: "支付确认",
        region: CGRect(x: 354, y: 1010, width: 174, height: 37), lobby: true)
    #expect(try JJRematchDetector.control(in: payment) == nil)
}

@Test func matchEndedDialogWorksEvenWithoutTheOldReplayButton() throws {
    let frame = try redrawRematchFixture(endedMatchFixture(), width: 882,
        erase: [CGRect(x: 244, y: 1423, width: 390, height: 151)])
    #expect(try JJRematchDetector.control(in: frame)?.kind == .confirmReturnToLobby)
}

@Test(arguments: [false, true])
func matchEndedDialogConfirmsOnceThenWaitsForLobbyEvenIfReplayStaysVisible(priorReplay: Bool) async throws {
    let target = JJMouseInputTarget(processID: 1, windowID: 1, applicationID: "com.tencent.xinWeChat",
        windowFrame: CGRect(x: 0, y: 0, width: 538, height: 1001))
    func observed(_ image: CGImage) throws -> JJRematchDetector.Observation {
        let action = try #require(try JJRematchDetector.control(in: image))
        return .init(target: target, point: CGPoint(x: action.point.x * 538, y: action.point.y * 1001),
                     control: action.kind, entryFee: action.entryFee)
    }
    let dialog = try observed(endedMatchFixture())
    let lobby = try observed(freeLobbyFixture())
    let replay = JJRematchDetector.Observation(target: target, point: CGPoint(x: 269, y: 880))
    #expect(dialog.control == .confirmReturnToLobby)
    #expect(lobby.control == .startEligibleGame)
    let lingering = Array(repeating: Optional(dialog), count: 40)
    let visibleReplay = Array(repeating: Optional(replay), count: 20)
    let frames = RematchObservations((priorReplay ? [replay, replay] : []) + lingering + visibleReplay
                                    + [lobby, lobby, dialog, dialog, nil, nil])
    let recorded = RematchClickRecorder()
    let opened = try await JJRematchDetector.clickConfirmedButton(using: recorded,
        observeButton: { await frames.next() }, verifyOpening: { recorded.points.contains(lobby.point) }, pause: {})
    #expect(opened)
    #expect(recorded.points == (priorReplay ? [replay.point, dialog.point, lobby.point] : [dialog.point, lobby.point]))
}
