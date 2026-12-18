// Offline review of a saved screenshot. No screen capture, input or live session.
import Foundation
import ImageIO
import Vision

func review(_ url: URL) throws -> String {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        throw CocoaError(.fileReadCorruptFile)
    }
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
    request.usesLanguageCorrection = false
    try VNImageRequestHandler(cgImage: image).perform([request])
    let labels = (request.results ?? []).compactMap { observation -> String? in
        guard let candidate = observation.topCandidates(1).first, candidate.confidence >= 0.5 else { return nil }
        return candidate.string.filter { !$0.isWhitespace }
    }
    // A modal takes priority over the underlying result page.
    if labels.contains(where: { $0.contains("段位保护") || $0.contains("段位保護") }) {
        return "段位保护弹窗"
    }
    if labels.contains("再来一局") || labels.contains("再來一局") {
        return "结算界面"
    }
    return "未确认结算或弹窗"
}

guard CommandLine.arguments.count == 2 else {
    fputs("用法：swift scripts/review-jj-screenshot.swift <本地截图>\n", stderr)
    exit(2)
}
do {
    print(try review(URL(fileURLWithPath: CommandLine.arguments[1])))
} catch {
    fputs("无法读取截图：\(error)\n", stderr)
    exit(1)
}
