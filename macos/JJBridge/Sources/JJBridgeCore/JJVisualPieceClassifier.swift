import CoreGraphics
import Foundation
import ImageIO
import Vision

struct JJVisualPieceClassification: Equatable {
    let code: String?
    let bestDistance: Float?
    let runnerUpDistance: Float?
    let distanceMargin: Float?
    let accepted: Bool
    let rejection: String?

    var confidenceBand: String {
        guard accepted, let bestDistance else { return "low" }
        if bestDistance <= 0.55, (distanceMargin ?? 0) >= 0.08 { return "high" }
        return "medium"
    }

    var diagnostic: String {
        let best = bestDistance.map { String(format: "%.4f", $0) } ?? "n/a"
        let runnerUp = runnerUpDistance.map { String(format: "%.4f", $0) } ?? "n/a"
        let margin = distanceMargin.map { String(format: "%.4f", $0) } ?? "n/a"
        return "piece=\(code ?? "unknown") distance=\(best) runnerUp=\(runnerUp) margin=\(margin) confidence=\(confidenceBand) accepted=\(accepted) rejection=\(rejection ?? "none")"
    }
}

private struct JJVisualAtlasMetadata: Decodable {
    struct Sample: Decodable {
        let code: String
        let row: Int
        let column: Int
    }

    let version: Int
    let cellSize: Int
    let columns: Int
    let samples: [Sample]
}

final class JJVisualPieceClassifier {
    private struct Template {
        let code: String
        let observation: VNFeaturePrintObservation
    }

    private let templates: [Template]

    init() throws {
        guard let metadataURL = Bundle.module.url(
            forResource: "jj-visual-piece-templates-v1",
            withExtension: "json"
        ), let atlasURL = Bundle.module.url(
            forResource: "jj-visual-piece-template-atlas",
            withExtension: "png"
        ) else {
            throw JJVisualBoardReaderError.standardBoardNotFound
        }
        let metadata = try JSONDecoder().decode(
            JJVisualAtlasMetadata.self,
            from: Data(contentsOf: metadataURL)
        )
        guard metadata.version == 1,
              metadata.cellSize == 64,
              metadata.columns > 0,
              metadata.samples.count == 32 else {
            throw JJVisualBoardReaderError.standardBoardNotFound
        }
        let source = CGImageSourceCreateWithURL(atlasURL as CFURL, nil)
        guard let source,
              let atlas = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw JJVisualBoardReaderError.invalidFrame
        }

        var loaded: [Template] = []
        loaded.reserveCapacity(metadata.samples.count)
        for sample in metadata.samples {
            let rect = CGRect(
                x: sample.column * metadata.cellSize,
                y: sample.row * metadata.cellSize,
                width: metadata.cellSize,
                height: metadata.cellSize
            )
            guard let cell = atlas.cropping(to: rect) else {
                throw JJVisualBoardReaderError.invalidFrame
            }
            loaded.append(Template(
                code: sample.code,
                observation: try Self.featurePrint(for: cell)
            ))
        }
        templates = loaded
    }

    func classify(
        frame: JJVisualFrame,
        centerX: Double,
        centerY: Double,
        xStep: Double,
        yStep: Double,
        isRed: Bool
    ) throws -> String? {
        try classifyDetailed(
            frame: frame,
            centerX: centerX,
            centerY: centerY,
            xStep: xStep,
            yStep: yStep,
            isRed: isRed
        ).code
    }

    func classifyDetailed(
        frame: JJVisualFrame,
        centerX: Double,
        centerY: Double,
        xStep: Double,
        yStep: Double,
        isRed: Bool
    ) throws -> JJVisualPieceClassification {
        guard let patch = Self.patch(
            frame: frame,
            centerX: centerX,
            centerY: centerY,
            xStep: xStep,
            yStep: yStep
        ) else {
            return JJVisualPieceClassification(
                code: nil,
                bestDistance: nil,
                runnerUpDistance: nil,
                distanceMargin: nil,
                accepted: false,
                rejection: "patch_unavailable"
            )
        }
        let current = try Self.featurePrint(for: patch)
        var bestDistanceByCode: [String: Float] = [:]
        for template in templates where template.code.first?.isUppercase == isRed {
            var distance: Float = 0
            try current.computeDistance(&distance, to: template.observation)
            if distance < bestDistanceByCode[template.code, default: .infinity] {
                bestDistanceByCode[template.code] = distance
            }
        }
        var matches = bestDistanceByCode.map { (code: $0.key, distance: $0.value) }
        matches.sort { $0.distance < $1.distance }
        let debugVisual = ProcessInfo.processInfo.environment["JJ_VISUAL_DEBUG"] == "1"
        if debugVisual {
            let detail = matches.prefix(3)
                .map { "\($0.code)=\(String(format: "%.4f", $0.distance))" }
                .joined(separator: " ")
            let verticalDetail: String
            if let flipped = Self.verticallyFlipped(patch) {
                let flippedPrint = try Self.featurePrint(for: flipped)
                var flippedMatches: [(String, Float)] = []
                for template in templates where template.code.first?.isUppercase == isRed {
                    var distance: Float = 0
                    try flippedPrint.computeDistance(&distance, to: template.observation)
                    flippedMatches.append((template.code, distance))
                }
                verticalDetail = flippedMatches
                    .sorted { $0.1 < $1.1 }
                    .prefix(3)
                    .map { "\($0.0)=\(String(format: "%.4f", $0.1))" }
                    .joined(separator: " ")
            } else {
                verticalDetail = "none"
            }
            fputs(
                "棋子识别 x=\(String(format: "%.1f", centerX)) y=\(String(format: "%.1f", centerY)) red=\(isRed) 原=\(detail) 翻=\(verticalDetail)\n",
                stderr
            )
        }
        guard let best = matches.first else {
            return JJVisualPieceClassification(
                code: nil, bestDistance: nil, runnerUpDistance: nil,
                distanceMargin: nil, accepted: false, rejection: "no_templates_for_side"
            )
        }
        let runnerUp = matches.dropFirst().first
        let margin = runnerUp.map { $0.distance - best.distance }
        let rejection: String?
        if best.distance >= 0.72 {
            rejection = "distance_over_threshold"
        } else if best.distance > 0.38, let margin, margin < 0.04 {
            rejection = "ambiguous_top_two"
        } else {
            rejection = nil
        }
        return JJVisualPieceClassification(
            code: rejection == nil ? best.code : nil,
            bestDistance: best.distance,
            runnerUpDistance: runnerUp?.distance,
            distanceMargin: margin,
            accepted: rejection == nil,
            rejection: rejection
        )
    }

    private static func featurePrint(for image: CGImage) throws -> VNFeaturePrintObservation {
        let request = VNGenerateImageFeaturePrintRequest()
        request.imageCropAndScaleOption = .scaleFill
        let handler = VNImageRequestHandler(cgImage: image)
        try handler.perform([request])
        guard let result = request.results?.first else {
            throw JJVisualBoardReaderError.lowConfidence
        }
        return result
    }

    private static func patch(
        frame: JJVisualFrame,
        centerX: Double,
        centerY: Double,
        xStep: Double,
        yStep: Double
    ) -> CGImage? {
        let size = 64
        var rgba = [UInt8](repeating: 0, count: size * size * 4)
        for row in 0..<size {
            for column in 0..<size {
                let u = Double(column) / Double(size - 1) * 2 - 1
                let v = Double(row) / Double(size - 1) * 2 - 1
                let color = frame.rgbBilinear(
                    x: centerX + u * xStep * 0.46,
                    y: centerY + v * yStep * 0.46
                )
                let index = (row * size + column) * 4
                rgba[index] = UInt8(clamping: Int(color.0.rounded()))
                rgba[index + 1] = UInt8(clamping: Int(color.1.rounded()))
                rgba[index + 2] = UInt8(clamping: Int(color.2.rounded()))
                rgba[index + 3] = 255
            }
        }
        let data = Data(rgba)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue
            | CGImageAlphaInfo.premultipliedLast.rawValue
        return CGImage(
            width: size,
            height: size,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: size * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    private static func verticallyFlipped(_ image: CGImage) -> CGImage? {
        let width = image.width
        let height = image.height
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue
                | CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
}
