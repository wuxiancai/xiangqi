import AppKit
import CoreGraphics
import Foundation
@preconcurrency import ScreenCaptureKit
@preconcurrency import Vision

/// Recognizes the active control on the result page.
public enum JJRematchDetector {
    enum Control: Hashable {
        case rematch, startEligibleGame, closeProtection, dismissReward, confirmReturnToLobby

        var isDismissal: Bool { self == .closeProtection || self == .dismissReward }
    }
    enum EntryFee: Equatable, Sendable {
        case noDisplayedFee, free, copper(UInt64)

        var isCopper: Bool {
            if case .copper = self { return true }
            return false
        }
    }
    private enum CloseGlyphEvidence { case absent, ambiguous, single(CGPoint) }

    public struct Observation: Sendable {
        public let target: JJMouseInputTarget
        public let point: CGPoint

        var control: Control = .rematch
        var entryFee: EntryFee = .noDisplayedFee

        public func agrees(with other: Observation) -> Bool {
            control == other.control && entryFee == other.entryFee && target == other.target && abs(point.x - other.point.x) <= 8 && abs(point.y - other.point.y) <= 8
        }
    }

    /// Image-normalized coordinates with a top-left origin, independent of
    /// window size, screen scale and player side. No fixed click coordinate.
    public static func buttonCenter(in image: CGImage) throws -> CGPoint? {
        try control(in: image)?.point
    }

    static func control(in image: CGImage) throws -> (kind: Control, point: CGPoint, entryFee: EntryFee)? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: image).perform([request])
        var buttons: [(point: CGPoint, textBox: CGRect)] = []
        var protectionTitleY: CGFloat?
        var rewardHeadings: [(point: CGPoint, exact: Bool, confident: Bool)] = []
        var textBounds: [CGRect] = []
        var upgradeTitles: [CGPoint] = []
        var upgradeCaptions: [CGPoint] = []
        var returnDialogHint = false
        var centeredConfirmation = false
        var hasTerminalText = false
        var hasUnrelatedDialog = false
        var lobbyButtons: [CGPoint] = []
        var lobbyHeading = false
        var hasProtectionCard = false
        var hasUpgradeCard = false
        var blockedEntry = false
        var nearbyFeeMarkers: [CGPoint] = []
        for result in request.results ?? [] {
            let box = result.boundingBox
            textBounds.append(CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height))
            guard let text = result.topCandidates(1).first, text.confidence >= 0.30 else { continue }
            let label = text.string.filter { !$0.isWhitespace }
            let center = CGPoint(x: box.midX, y: 1 - box.midY)
            if (0.28...0.72).contains(center.x), (0.42...0.55).contains(center.y),
               ["比赛已经结束", "比賽已經結束", "回大厅", "回大廳"].contains(where: label.contains) {
                returnDialogHint = true
            }
            if (0.39...0.61).contains(center.x), (0.53...0.64).contains(center.y),
               ["确定", "確定", "确认", "確認"].contains(label) {
                centeredConfirmation = true
            }
            if (0.84...0.92).contains(center.y) {
                if (0.19...0.43).contains(center.x), ["保护卡", "保護卡"].contains(where: label.contains) { hasProtectionCard = true }
                if (0.57...0.81).contains(center.x), ["升级卡", "升級卡"].contains(where: label.contains) { hasUpgradeCard = true }
            }
            if ["铜币", "銅幣", "入场费", "入場費", "费用", "費用", "消耗"].contains(where: label.contains) {
                nearbyFeeMarkers.append(center)
            }
            if ["收费", "收費", "付费", "付費", "门票", "門票", "参赛费", "參賽費",
                "金币", "金幣", "元宝", "元寶", "钻石", "鑽石", "充值", "购买", "購買", "扣除", "兑换", "兌換",
                "余额不足", "餘額不足", "铜币不足", "銅幣不足", "铜币不够", "銅幣不夠", "补足", "補足",
                "下注", "押注", "赌注", "賭注", "押金", "筹码", "籌碼", "真钱", "真錢", "人民币", "人民幣",
                "¥", "￥", "$", "看视频", "看視頻", "看广告", "看廣告", "观看广告", "觀看廣告", "领取", "領取"].contains(where: label.contains)
                || label.range(of: #"[0-9]+(?:[.．][0-9]+)?(?:元|USD|CNY|RMB)"#, options: [.regularExpression, .caseInsensitive]) != nil
                || ((0.20...0.84).contains(center.y) && ["取消", "确认", "確認", "正在匹配", "匹配中"].contains(label)) {
                blockedEntry = true
            }
            // Decorative punctuation at the end, and a weaker title OCR
            // result at 1× scale, are both seen on the two-medal result.
            if (0.32...0.68).contains(center.x), (0.30...0.45).contains(center.y),
               ["结算奖励", "結算獎勵"].contains(where: label.contains) {
                rewardHeadings.append((center, isRewardHeading(label), text.confidence >= 0.5))
            }
            guard text.confidence >= 0.5 else { continue }
            if ["象棋", "JJ象棋"].contains(label), (0.32...0.68).contains(center.x), (0.005...0.085).contains(center.y) {
                lobbyHeading = true
            }
            if ["开始对弈", "開始對弈"].contains(label), (0.36...0.64).contains(center.x),
               (0.72...0.81).contains(center.y), (0.14...0.32).contains(box.width), box.height >= 0.017 {
                lobbyButtons.append(center)
            }
            if label.contains("段位保护") || label.contains("段位保護") {
                protectionTitleY = center.y
            }
            if (0.22...0.78).contains(center.x), (0.22...0.64).contains(center.y) {
                if ["快速升级", "快速升級"].contains(label) { upgradeTitles.append(center) }
                if ["看视频", "看視頻"].contains(where: label.contains),
                   ["额外分数", "額外分數"].contains(where: label.contains) {
                    upgradeCaptions.append(center)
                }
            }
            if ["对局结束", "對局結束", "超时判负", "超時判負", "棋局结束", "棋局結束", "获胜", "獲勝"].contains(where: label.contains) {
                hasTerminalText = true
            }
            if ["支付", "付款", "授权", "授權", "验证码", "驗證碼", "安全验证", "安全驗證", "登录", "登入", "隐私", "隱私"].contains(where: label.contains) {
                hasUnrelatedDialog = true
            }
            if ["再来一局", "再來一局"].contains(label), (0.20...0.80).contains(center.x),
               (0.65...0.96).contains(center.y), box.width >= 0.08, box.height >= 0.012 {
                buttons.append((center, box))
            }
        }
        guard !hasUnrelatedDialog else { return nil }
        if returnDialogHint || centeredConfirmation
            || (!buttons.isEmpty && hasReturnConfirmPalette(in: image, point: CGPoint(x: 0.50, y: 0.578))) {
            // The ordinary replay can remain bright behind this dialog. A
            // central confirmation is never enough to authorize input.
            guard !blockedEntry, rewardHeadings.isEmpty, upgradeTitles.isEmpty, upgradeCaptions.isEmpty,
                  protectionTitleY == nil, lobbyButtons.isEmpty,
                  let confirm = try confirmedMatchEndReturnButton(in: image) else { return nil }
            return (.confirmReturnToLobby, confirm, .noDisplayedFee)
        }
        let rankedLobbyMarkers = lobbyHeading && hasProtectionCard && hasUpgradeCard
        if rankedLobbyMarkers, lobbyButtons.isEmpty, !blockedEntry,
           rewardHeadings.isEmpty, upgradeTitles.isEmpty, upgradeCaptions.isEmpty, protectionTitleY == nil, buttons.isEmpty,
           let title = try localizedLobbyTitle(in: image) {
            // OCR can mis-segment the large title when the smaller fee text
            // below changes. Re-read the title alone rather than fuzzy-match.
            lobbyButtons.append(title)
        }
        if rankedLobbyMarkers || !lobbyButtons.isEmpty {
            // Recognize the ordinary ranked lobby and the fee on this very
            // button. A nearby currency word or an obscured title is not enough.
            guard lobbyButtons.count == 1, let start = lobbyButtons.first,
                  rankedLobbyMarkers, !blockedEntry,
                  rewardHeadings.isEmpty, upgradeTitles.isEmpty, upgradeCaptions.isEmpty,
                  protectionTitleY == nil, buttons.isEmpty,
                  let fee = try verifiedLobbyFee(in: image, point: start) else { return nil }
            if !fee.isCopper && nearbyFeeMarkers.contains(where: { abs($0.x - start.x) <= 0.26 && abs($0.y - start.y) <= 0.12 }) {
                return nil
            }
            return (.startEligibleGame, start, fee)
        }
        // Medal titles vary; the exact settlement heading identifies this
        // layout. The dimmed replay label is evidence of an overlay, not an
        // input target. Conflicting dialog evidence never grants a blank tap.
        if !rewardHeadings.isEmpty {
            guard rewardHeadings.count == 1, let heading = rewardHeadings.first,
                  upgradeTitles.isEmpty, upgradeCaptions.isEmpty, protectionTitleY == nil,
                  buttons.count == 1, let button = buttons.first,
                  abs(heading.point.x - button.point.x) <= 0.08,
                  isDimmedResultButton(in: image, textBox: button.textBox) else { return nil }
            if !(heading.exact && heading.confident) {
                // Require the same exact title, minus the colon, in a second
                // tightly localized OCR read. A broad substring alone cannot dismiss a popup.
                let strip = CGRect(x: 0.36, y: heading.point.y - 0.028, width: 0.28, height: 0.055)
                guard let localized = try readTextStrip(in: image, region: strip, height: 150),
                      localized.results.count == 1, let title = localized.results.first?.topCandidates(1).first,
                      title.confidence >= 0.30, isRewardHeading(title.string) else { return nil }
            }
            return settlementRewardBlank(in: image, below: heading.point, above: button.point, textBounds: textBounds)
                .map { (.dismissReward, $0, .noDisplayedFee) }
        }
        // The upgrade modal owns the page even while the underlying replay
        // label stays bright. Either marker blocks replay; closing also needs
        // the matching title, caption, a result button and one aligned X.
        if !upgradeTitles.isEmpty || !upgradeCaptions.isEmpty {
            guard upgradeTitles.count == 1, let title = upgradeTitles.first,
                  upgradeCaptions.count == 1, let caption = upgradeCaptions.first,
                  abs(caption.x - title.x) <= 0.15, (0.025...0.13).contains(caption.y - title.y),
                  buttons.count == 1, let button = buttons.first, button.point.y - title.y >= 0.15 else { return nil }
            return closeGlyph(in: image, titleY: title.y).map { (.closeProtection, $0, .noDisplayedFee) }
        }
        if let protectionTitleY {
            guard buttons.count == 1 || hasTerminalText else { return nil }
            return closeGlyph(in: image, titleY: protectionTitleY).map { (.closeProtection, $0, .noDisplayedFee) }
        }
        guard buttons.count == 1, let button = buttons.first else { return nil }
        let dimmed = isDimmedResultButton(in: image, textBox: button.textBox)
        // A visible label is not necessarily clickable: the same result label
        // is readable through a translucent mask. Only look for the matching
        // close shape above that specific, visibly dimmed result button.
        let bottom = min(0.75, button.point.y - 0.08)
        guard bottom > 0.21 else { return nil }
        let width = CGFloat(image.width), height = CGFloat(image.height)
        let region = CGRect(x: 0.78 * width, y: 0.21 * height, width: 0.18 * width,
                            height: (bottom - 0.21) * height).integral
        switch closeGlyphEvidence(in: image, region: region) {
        case .absent:
            guard !dimmed, !blockedEntry else { return nil }
            let costY = 1 - button.textBox.minY + 0.004
            let costRegion = CGRect(x: button.point.x - 0.18, y: costY,
                                    width: 0.36, height: min(0.066, 0.997 - costY))
            guard let fee = try verifiedEntryFee(in: image, region: costRegion, allowsUnlabeled: true) else { return nil }
            if !fee.isCopper && nearbyFeeMarkers.contains(where: {
                abs($0.x - button.point.x) <= 0.26 && abs($0.y - button.point.y) <= 0.12
            }) { return nil }
            return (.rematch, button.point, fee)
        case .ambiguous: return nil
        case .single(let point): return dimmed ? (.closeProtection, point, .noDisplayedFee) : nil
        }
    }

    // Vision reads the title but omits the × glyph. Normalize the title's
    // right-hand strip and find its four bright diagonal arms on a dark disc.
    private static func closeGlyph(in image: CGImage, titleY: CGFloat) -> CGPoint? {
        let scale = CGFloat(image.width) / 538
        let strip = CGRect(x: 0.78 * CGFloat(image.width), y: titleY * CGFloat(image.height) - 18 * scale,
                           width: 0.18 * CGFloat(image.width), height: 36 * scale).integral
        if case .single(let point) = closeGlyphEvidence(in: image, region: strip) { return point }
        return nil
    }

    private static func verifiedLobbyFee(in image: CGImage, point: CGPoint) throws -> EntryFee? {
        let width = CGFloat(image.width), height = CGFloat(image.height)
        func rect(x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat) -> CGRect {
            CGRect(x: (x - w / 2) * width, y: (y - h / 2) * height, width: w * width, height: h * height).integral
        }
        let colorY = point.y + 0.016
        for side: CGFloat in [-1, 1] {
            guard let gold = medianRGB(in: image, rect: rect(x: point.x + 0.103 * side, y: colorY, w: 0.032, h: 0.022)),
                  gold.0 >= 218, gold.1 >= 166, gold.0 - gold.1 >= 24, gold.1 - gold.2 >= 48,
                  let blue = medianRGB(in: image, rect: rect(x: point.x + 0.256 * side, y: colorY, w: 0.032, h: 0.022)),
                  blue.0 <= 70, blue.1 >= 15, blue.2 - blue.1 >= 12, blue.1 - blue.0 >= 10 else { return nil }
        }
        return try verifiedEntryFee(in: image, region: CGRect(x: point.x - 0.115, y: point.y + 0.012,
                                                              width: 0.23, height: 0.052), allowsUnlabeled: false)
    }

    /// Accept just the displayed cost, not a balance, top-up or a currency
    /// mentioned elsewhere. Full-width digits and the two Chinese spellings
    /// are equivalent; a bare amount is never authorized.
    static func entryFee(from label: String) -> EntryFee? {
        let clean = (label.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? label)
            .filter { !$0.isWhitespace }
        if ["免费", "免費"].contains(clean) { return .free }
        let amount = #"(?:[0-9]{1,3}(?:[,，][0-9]{3})+|[0-9]+)"#
        let prefix = #"(?:(?:入场费|入場費|消耗)[:：]?)?"#
        let units = #"(?:铜币|銅幣)"#
        let pattern = "^" + prefix + "(?:" + amount + "(?:枚)?" + units + "|" + units + "[:×xX]" + amount + ")$"
        guard clean.range(of: pattern, options: .regularExpression) != nil,
              let digits = clean.range(of: amount, options: .regularExpression),
              let count = UInt64(clean[digits].filter { $0 != "," && $0 != "，" }) else { return nil }
        return .copper(count)
    }

    private static func confirmedMatchEndReturnButton(in image: CGImage) throws -> CGPoint? {
        let messageArea = CGRect(x: 0.15, y: 0.439, width: 0.70, height: 0.103)
        guard let message = try readTextStrip(in: image, region: messageArea, height: 155),
              (1...3).contains(message.results.count) else { return nil }
        let lines = message.results.sorted { $0.boundingBox.midY > $1.boundingBox.midY }
            .compactMap { $0.topCandidates(1).first }
        guard lines.count == message.results.count, lines.allSatisfy({ $0.confidence >= 0.30 }) else { return nil }
        let punctuation = #",，。.!！“”‘’"'"#
        let normalized = lines.map(\.string).joined().filter { !$0.isWhitespace && !punctuation.contains($0) }
        guard ["比赛已经结束点击确认返回大厅", "比賽已經結束點擊確認返回大廳"].contains(normalized) else { return nil }

        let buttonArea = CGRect(x: 0.40, y: 0.543, width: 0.20, height: 0.071)
        guard let button = try readTextStrip(in: image, region: buttonArea, height: 325),
              button.results.count == 1, let word = button.results.first,
              let text = word.topCandidates(1).first, text.confidence >= 0.30,
              ["确定", "確定"].contains(text.string.filter { !$0.isWhitespace }) else { return nil }
        let box = word.boundingBox
        let point = CGPoint(x: buttonArea.minX + box.midX * buttonArea.width,
                            y: buttonArea.minY + (1 - box.midY) * buttonArea.height)
        guard (0.455...0.545).contains(point.x), (0.552...0.607).contains(point.y),
              (0.07...0.18).contains(box.width * buttonArea.width), box.height * buttonArea.height >= 0.016,
              hasReturnConfirmPalette(in: image, point: point) else { return nil }
        return point
    }

    private static func hasReturnConfirmPalette(in image: CGImage, point: CGPoint) -> Bool {
        let width = CGFloat(image.width), height = CGFloat(image.height)
        func patch(_ x: CGFloat) -> CGRect {
            CGRect(x: (x - 0.012) * width, y: (point.y - 0.009) * height,
                   width: 0.024 * width, height: 0.018 * height).integral
        }
        for side: CGFloat in [-1, 1] {
            guard let green = medianRGB(in: image, rect: patch(point.x + 0.066 * side)),
                  green.0 >= 125, green.1 >= 145, green.1 - green.0 >= 8, green.1 - green.2 >= 70,
                  let beige = medianRGB(in: image, rect: patch(point.x + 0.20 * side)),
                  beige.0 >= 195, beige.1 >= 174, beige.2 >= 138,
                  beige.0 - beige.1 >= 10, beige.1 - beige.2 >= 15 else { return false }
        }
        return true
    }

    private static func localizedLobbyTitle(in image: CGImage) throws -> CGPoint? {
        let region = CGRect(x: 0.32, y: 0.74, width: 0.36, height: 0.049)
        guard let read = try readTextStrip(in: image, region: region, height: 127), read.results.count == 1,
              let word = read.results.first, let text = word.topCandidates(1).first, text.confidence >= 0.5,
              ["开始对弈", "開始對弈"].contains(text.string.filter { !$0.isWhitespace }) else { return nil }
        let box = word.boundingBox
        let center = CGPoint(x: region.minX + box.midX * region.width, y: region.minY + (1 - box.midY) * region.height)
        guard (0.36...0.64).contains(center.x), (0.72...0.81).contains(center.y),
              (0.14...0.32).contains(box.width * region.width), box.height * region.height >= 0.017 else { return nil }
        return center
    }

    private static func verifiedEntryFee(in image: CGImage, region: CGRect, allowsUnlabeled: Bool) throws -> EntryFee? {
        guard let read = try readTextStrip(in: image, region: region, height: 200) else { return nil }
        if read.results.isEmpty {
            // Only the existing ordinary replay can have no fee label. The
            // narrow top edge can include the replay artwork's lower trim.
            // Marks below that edge must not be mistaken for an empty strip.
            guard allowsUnlabeled, let gray = luminance(read.crop, width: 64, height: 32) else { return nil }
            var markedRows = 0
            for y in 4..<32 {
                let row = y * 64
                var horizontalEdges = 0
                for x in 1..<64 {
                    let current = Int(gray[row + x])
                    let previous = Int(gray[row + x - 1])
                    if abs(current - previous) >= 28 { horizontalEdges += 1 }
                }
                if horizontalEdges >= 3 { markedRows += 1 }
            }
            return markedRows >= 3 ? nil : .noDisplayedFee
        }
        guard read.results.count == 1, let text = read.results[0].topCandidates(1).first,
              text.confidence >= 0.5 else { return nil }
        return entryFee(from: text.string)
    }

    private static func readTextStrip(in image: CGImage, region: CGRect, height scaledHeight: Int) throws
        -> (crop: CGImage, results: [VNRecognizedTextObservation])? {
        guard region.height >= 0.020, CGRect(x: 0, y: 0, width: 1, height: 1).contains(region) else { return nil }
        let width = CGFloat(image.width), height = CGFloat(image.height)
        let pixels = CGRect(x: region.minX * width, y: region.minY * height,
                            width: region.width * width, height: region.height * height).integral
        guard let crop = image.cropping(to: pixels),
              let context = CGContext(data: nil, width: 480, height: scaledHeight, bitsPerComponent: 8,
                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(crop, in: CGRect(x: 0, y: 0, width: 480, height: scaledHeight))
        guard let enlarged = context.makeImage() else { return nil }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: enlarged).perform([request])
        return (crop, request.results ?? [])
    }

    private static func medianRGB(in image: CGImage, rect: CGRect) -> (Int, Int, Int)? {
        guard let crop = image.cropping(to: rect), let rgb = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var pixels = [UInt8](repeating: 0, count: 8 * 6 * 4)
        let success = pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: 8, height: 6, bitsPerComponent: 8,
                bytesPerRow: 32, space: rgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                    | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.draw(crop, in: CGRect(x: 0, y: 0, width: 8, height: 6))
            return true
        }
        guard success else { return nil }
        func channel(_ c: Int) -> Int { Int((0..<48).map { pixels[4 * $0 + c] }.sorted()[24]) }
        return (channel(0), channel(1), channel(2))
    }

    private static func isRewardHeading(_ label: String) -> Bool {
        let text = label.filter { !$0.isWhitespace }
        let bare = text.replacingOccurrences(of: "[:：]$", with: "", options: .regularExpression)
        return ["结算奖励", "結算獎勵"].contains(bare)
    }

    private static func settlementRewardBlank(in image: CGImage, below title: CGPoint, above replay: CGPoint,
                                              textBounds: [CGRect]) -> CGPoint? {
        // Stay below the medal/board and above (and centered away from) the
        // replay/share controls. The patch must be visibly empty in this frame.
        let point = CGPoint(x: replay.x, y: replay.y - 0.14)
        guard (0.40...0.60).contains(point.x), (0.74...0.80).contains(point.y),
              point.y - title.y >= 0.28 else { return nil }
        let normalized = CGRect(x: point.x - 0.08, y: point.y - 0.025, width: 0.16, height: 0.05)
        guard !textBounds.contains(where: { $0.intersects(normalized) }) else { return nil }
        let width = CGFloat(image.width), height = CGFloat(image.height)
        let region = CGRect(x: normalized.minX * width, y: normalized.minY * height,
                            width: normalized.width * width, height: normalized.height * height).integral
        guard let crop = image.cropping(to: region), let pixels = luminance(crop, width: 24, height: 12),
              let darkest = pixels.min(), let brightest = pixels.max(),
              (12...90).contains(darkest), Int(brightest) - Int(darkest) <= 14 else { return nil }
        return point
    }

    private static func isDimmedResultButton(in image: CGImage, textBox: CGRect) -> Bool {
        let imageWidth = CGFloat(image.width), imageHeight = CGFloat(image.height)
        let cropRect = CGRect(x: (textBox.midX - textBox.width * 0.45) * imageWidth,
                              y: (1 - textBox.midY - textBox.height * 0.55) * imageHeight,
                              width: textBox.width * 0.90 * imageWidth,
                              height: textBox.height * 1.10 * imageHeight).integral
        guard let crop = image.cropping(to: cropRect), let pixels = luminance(crop, width: 32, height: 12) else {
            return true // unreadable button is never considered immediately actionable
        }
        let ordered = pixels.sorted()
        return ordered[ordered.count / 2] < 138
    }

    private static func luminance(_ image: CGImage, width: Int, height: Int) -> [UInt8]? {
        var pixels = [UInt8](repeating: 0, count: width * height)
        let drawn = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? pixels : nil
    }

    private static func closeGlyphEvidence(in image: CGImage, region: CGRect) -> CloseGlyphEvidence {
        guard let crop = image.cropping(to: region) else { return .ambiguous }
        let scale = 538 / CGFloat(image.width)
        let width = 97, height = Int((region.height * scale).rounded())
        guard (15...720).contains(height), let pixels = luminance(crop, width: width, height: height) else { return .ambiguous }
        var hits: [CGPoint] = []
        for y in 7..<(height - 7) {
            for x in 7..<(width - 7) {
                func bright(_ dx: Int, _ dy: Int) -> Bool { pixels[(y + dy) * width + x + dx] >= 180 }
                if bright(0, 0), [4, 6].allSatisfy({ r in
                    bright(r, r) && bright(-r, r) && bright(r, -r) && bright(-r, -r)
                    && !bright(0, r) && !bright(0, -r) && !bright(r, 0) && !bright(-r, 0)
                }) { hits.append(CGPoint(x: x, y: y)) }
            }
        }
        guard let first = hits.first else { return .absent }
        guard hits.allSatisfy({ abs($0.x - first.x) <= 4 && abs($0.y - first.y) <= 4 }) else { return .ambiguous }
        return .single(CGPoint(x: (region.minX + (first.x + 0.5) * region.width / CGFloat(width)) / CGFloat(image.width),
                               y: (region.minY + (first.y + 0.5) * region.height / CGFloat(height)) / CGFloat(image.height)))
    }

    public static func observe(windowTitle: String = "JJ象棋") async throws -> Observation? {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let windows = content.windows.filter {
            $0.title == windowTitle && $0.owningApplication?.bundleIdentifier == "com.tencent.xinWeChat"
                && $0.frame.width > 200 && $0.frame.height > 300
        }
        guard windows.count == 1, let window = windows.first, let owner = window.owningApplication else { return nil }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let rectangle = filter.contentRect
        // Never assume a title-bar offset; reject mismatched geometry.
        guard abs(rectangle.width - window.frame.width) <= 2,
              abs(rectangle.height - window.frame.height) <= 2 else { return nil }
        let config = SCStreamConfiguration()
        config.width = Int(rectangle.width.rounded())
        config.height = Int(rectangle.height.rounded())
        config.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        guard let (kind, center, fee) = try control(in: image) else { return nil }
        let target = JJMouseInputTarget(processID: owner.processID, windowID: window.windowID,
            applicationID: "com.tencent.xinWeChat", windowFrame: window.frame)
        let point = CGPoint(x: target.windowFrame.minX + center.x * target.windowFrame.width,
                            y: target.windowFrame.minY + center.y * target.windowFrame.height)
        return Observation(target: target, point: point, control: kind, entryFee: fee)
    }

    public static func clickConfirmedButton(
        using poster: any JJMouseEventPosting,
        verifyOpening: @escaping @Sendable () async throws -> Bool
    ) async throws -> Bool {
        try await clickConfirmedButton(using: poster, observeButton: {
            do { return try await observe() }
            catch is CancellationError { throw CancellationError() }
            catch { return nil } // Capture may be briefly unavailable during the transition.
        }, verifyOpening: verifyOpening, targetIsFrontmost: { target in
            await MainActor.run { NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processID }
        })
    }

    static func clickConfirmedButton(
        using poster: any JJMouseEventPosting,
        observeButton: @Sendable () async throws -> Observation?,
        verifyOpening: @Sendable () async throws -> Bool = { false },
        targetIsFrontmost: @Sendable (JJMouseInputTarget) async -> Bool = { _ in true },
        pause: @Sendable () async throws -> Void = { try await Task.sleep(for: .milliseconds(350)) }
    ) async throws -> Bool {
        var previous: Observation?
        var clicked: Set<Control> = []
        var selectedTarget: JJMouseInputTarget?
        var closedMask: Observation?
        var absent = 0
        var probedAfterInput = false
        var waitingForForeground = false
        var loggedDismissal = false
        while true {
            try Task.checkCancellation()
            let current = try await observeButton()
            try Task.checkCancellation()
            if let current {
                absent = 0
                if let selectedTarget, current.target != selectedTarget { return false }
                selectedTarget = current.target
                if waitingForForeground, !(await targetIsFrontmost(current.target)) {
                    previous = nil
                    try await pause()
                    continue
                }
                try Task.checkCancellation()
                let returningToLobby = clicked.contains(.confirmReturnToLobby)
                if !returningToLobby, !clicked.contains(.rematch), current.control.isDismissal,
                   let closedMask, !closedMask.agrees(with: current) { return false }
                // This specific confirmation can interrupt either a result
                // screen or an earlier attempted replay. Once confirmed, only
                // the verified new lobby entry is actionable, not stale replay.
                let allowedAfterReplay = current.control == .startEligibleGame || current.control == .confirmReturnToLobby
                let canPost = !clicked.contains(.startEligibleGame)
                    && (returningToLobby ? current.control == .startEligibleGame
                                         : (!clicked.contains(.rematch) || allowedAfterReplay))
                    && (!current.control.isDismissal || closedMask == nil)
                if canPost, let last = previous, last.agrees(with: current), !clicked.contains(current.control) {
                    if !current.control.isDismissal, let closedMask, !loggedDismissal {
                        fputs("JJ_REMATCH_DISMISS_CONFIRMED kind=\(closedMask.control)\n", stderr)
                        loggedDismissal = true
                    }
                    fputs("JJ_REMATCH_CONTROL_CONFIRMED kind=\(current.control)\n", stderr)
                    do {
                        try poster.click(at: current.point, target: current.target)
                    } catch JJMouseInputError.foregroundUnavailableBeforeClick {
                        // No previous evidence may authorize input after focus
                        // returns. Stay read-only until two fresh matching frames.
                        fputs("JJ_REMATCH_INPUT_DEFERRED reason=foreground_unavailable eventPosted=false\n", stderr)
                        waitingForForeground = true
                        previous = nil
                        try await pause()
                        continue
                    }
                    fputs("JJ_REMATCH_CONTROL_POSTED kind=\(current.control)\n", stderr)
                    clicked.insert(current.control)
                    if current.control.isDismissal { closedMask = current }
                    probedAfterInput = false
                }
            } else {
                absent += 1
                let didRequestOpening = clicked.contains(.rematch) || clicked.contains(.startEligibleGame)
                let openingProbeInterval = didRequestOpening && !probedAfterInput ? 2 : 12
                if absent >= openingProbeInterval {
                    // Disappearing text could be an animation, a covered page,
                    // or the lobby. Don't leave the transition on absence alone.
                    let opened = try await verifyOpening()
                    try Task.checkCancellation()
                    if opened { return didRequestOpening }
                    absent = 0
                    probedAfterInput = didRequestOpening
                }
            }
            previous = current
            try await pause()
        }
    }
}
