import Accelerate
import CoreGraphics
import CoreML
import Foundation

struct OCRRun {
    let text: String
    let frame: OCRBox
    let score: Float
    let confidence: [UInt8]
    /// One box per UTF-16 unit, matching the ranges in SensitiveRules.
    let glyphs: [CGRect?]
    var rect: CGRect { frame.bounds }
}

/// The same PP-OCR weights as the Windows release, converted offline.
/// Keep model loading on demand. Reuse the models on the serial OCR worker.
/// Vision text requests can launch a multi-GB ANE compilation even when
/// a CPU device is specified on the request's public compute stages.
final class LocalOCR {
    private let directory: URL
    private let detector: MLModel
    private let reader: Reader
    private var korean: Reader?

    init() throws {
        guard let directory = Bundle.module.url(forResource: "OCRModels", withExtension: nil) else {
            throw CocoaError(.fileNoSuchFile)
        }
        self.directory = directory
        detector = try Self.load("det", from: directory)
        reader = try Reader("rec", from: directory)
    }

    private static func load(_ name: String, from directory: URL) throws -> MLModel {
        let config = MLModelConfiguration()
        config.computeUnits = .cpuOnly
        return try MLModel(contentsOf: directory.appendingPathComponent(name + ".mlmodelc"), configuration: config)
    }

    private struct Reader {
        let model: MLModel
        let alphabet: [String]

        init(_ name: String, from directory: URL) throws {
            model = try LocalOCR.load(name, from: directory)
            let data = try String(contentsOf: directory.appendingPathComponent(name + ".txt"), encoding: .utf8)
            var keys = data.components(separatedBy: "\n")
            if keys.last == "" { keys.removeLast() }
            alphabet = [""] + keys + [" "]
            guard alphabet.count == (name == "ko" ? 11947 : 18710) else { throw CocoaError(.fileReadCorruptFile) }
        }

        func decode(_ row: Row, prediction: MLFeatureProvider? = nil) throws -> OCRRun? {
            let box = row.box, ratio = row.ratio
            let result = try prediction ?? model.prediction(from: row.data)
            guard let indices = result.featureValue(for: "indices")?.multiArrayValue,
                  let scores = result.featureValue(for: "scores")?.multiArrayValue,
                  indices.count == scores.count, indices.count > 0 else { throw CocoaError(.fileReadCorruptFile) }
            var last = 0, total: Float = 0
            var tokens: [(Int, String)] = []
            for i in 0..<indices.count {
                let key = indices[i].intValue
                defer { last = key }
                guard key != 0, key != last, alphabet.indices.contains(key) else { continue }
                tokens.append((i, alphabet[key]))
                total += scores[i].floatValue
            }
            guard !tokens.isEmpty else { return nil }
            let step = ratio / CGFloat(indices.count)
            var text = "", glyphs: [CGRect?] = []
            for (i, token) in tokens.enumerated() {
                let center = CGFloat(token.0) + 0.5
                let left = i == 0 ? center - 1 : (center + CGFloat(tokens[i - 1].0) + 0.5) / 2
                let right = i + 1 == tokens.count ? center + 1 : (center + CGFloat(tokens[i + 1].0) + 0.5) / 2
                let lo = min(1, max(0, left, center - 3) * step)
                let hi = min(1, min(right, center + 3) * step)
                let glyph = token.1
                text += glyph
                glyphs.append(glyph.trimmingCharacters(in: .whitespaces).isEmpty ? nil : box.span(lo, hi))
                if glyph.utf16.count > 1 { glyphs.append(contentsOf: repeatElement(nil, count: glyph.utf16.count - 1)) }
            }
            return OCRRun(text: text, frame: box, score: total / Float(tokens.count),
                          confidence: tokens.map { UInt8(clamping: Int((scores[$0.0].floatValue * 100).rounded())) }, glyphs: glyphs)
        }
    }

    func locate(in image: CGImage) throws -> [OCRBox] {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let scale = min(1664 / max(w, h), sqrt(1_020_000 / (w * h)), max(1, min(2, 736 / min(w, h))))
        let dw = max(1, Int((w * scale / 32).rounded())) * 32
        let dh = max(1, Int((h * scale / 32).rounded())) * 32
        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        let data = try input(image, region: OCRBox(rect), width: dw, height: dh, stride: dw)
        let output = try detector.prediction(from: data)
        guard let mask = output.featureValue(for: "mask")?.multiArrayValue,
              mask.count == dw * dh, mask.dataType == .float32,
              mask.strides.suffix(2).map(\.intValue) == [dw, 1] else { throw CocoaError(.fileReadCorruptFile) }
        return mask.withUnsafeBytes { bytes in
            OCRBox.detect(bytes.bindMemory(to: Float.self), width: dw, height: dh, original: rect.size)
        }
    }

    private struct Row {
        let data: MLFeatureProvider
        let box: OCRBox
        let ratio: CGFloat
    }

    private func prepare(_ image: CGImage, region: OCRBox) throws -> Row? {
        let box = region.readingDirection
        guard box.width > 0, box.height > 0 else { return nil }
        let width = min(2048, max(1, Int(ceil(48 * box.width / box.height))))
        let stride = max(320, ((width + 31) / 32) * 32)
        let data = try input(image, region: box, width: width, height: 48, stride: stride)
        return Row(data: data, box: box, ratio: CGFloat(stride) / CGFloat(width))
    }

    private func read(_ row: Row, prediction: MLFeatureProvider?) throws -> OCRRun? {
        let primary = try reader.decode(row, prediction: prediction)
        if (primary?.score ?? 0) < 0.93 {
            if korean == nil { korean = try Reader("ko", from: directory) }
            if let other = try korean?.decode(row),
               other.score >= 0.5, other.score > primary?.score ?? 0 {
                let hangul = other.text.unicodeScalars.filter { (0xAC00...0xD7AF).contains($0.value) }.count
                if hangul * 10 >= 4 * max(1, other.text.filter({ $0.isLetter || $0.isNumber }).count) { return other }
            }
        }
        return primary
    }

    func recognize(_ image: CGImage, batchSize: Int = 4) throws -> [OCRRun] {
        let boxes = try autoreleasepool { try locate(in: image) }
        // Bound both the lifetime and count of model inputs, including 2048 px
        // wide headers. Some runtimes require single predictions for mixed shapes.
        let limit = min(4, max(1, batchSize))
        var runs: [OCRRun] = []
        for start in stride(from: 0, to: boxes.count, by: limit) {
            try Task.checkCancellation()
            try autoreleasepool {
                let rows = try boxes[start..<min(start + limit, boxes.count)].compactMap { try prepare(image, region: $0) }
                let batch = rows.count < 2 ? nil : try? reader.model.predictions(fromBatch: MLArrayBatchProvider(array: rows.map(\.data)))
                for (i, row) in rows.enumerated() {
                    try Task.checkCancellation()
                    let output = batch?.count == rows.count ? batch?.features(at: i) : nil
                    if let line = try read(row, prediction: output), line.score >= 0.5 { runs.append(line) }
                }
            }
        }
        return runs
    }

    /// Draw the oriented crop directly at the model size. Core Graphics
    /// supplies interpolated sRGB, vDSP deinterleaves and normalizes BGR.
    private func input(_ image: CGImage, region: OCRBox, width: Int, height: Int, stride: Int) throws -> MLFeatureProvider {
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: info), let base = context.data else { throw CocoaError(.fileReadUnknown) }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let right = region.right, down = region.down, origin = region.origin
        let map = CGAffineTransform(a: right.x / CGFloat(width), b: -right.y / CGFloat(width),
                                    c: -down.x / CGFloat(height), d: down.y / CGFloat(height),
                                    tx: origin.x + down.x, ty: CGFloat(image.height) - origin.y - down.y)
        context.concatenate(map.inverted())
        context.interpolationQuality = .low
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let tensor = try MLMultiArray(shape: [1, 3, NSNumber(value: height), NSNumber(value: stride)], dataType: .float32)
        let output = tensor.dataPointer.assumingMemoryBound(to: Float.self)
        let rgb = base.assumingMemoryBound(to: UInt8.self)
        var gain: Float = 1 / 127.5, offset: Float = -1
        for channel in 0..<3 {
            let plane = output + channel * height * stride
            if stride == width {
                vDSP_vfltu8(rgb + channel, 4, plane, 1, vDSP_Length(width * height))
                vDSP_vsmsa(plane, 1, &gain, &offset, plane, 1, vDSP_Length(width * height))
            } else {
                for y in 0..<height {
                    let row = plane + y * stride
                    vDSP_vfltu8(rgb + y * width * 4 + channel, 4, row, 1, vDSP_Length(width))
                    vDSP_vsmsa(row, 1, &gain, &offset, row, 1, vDSP_Length(width))
                    vDSP_vclr(row + width, 1, vDSP_Length(stride - width))
                }
            }
        }
        return try MLDictionaryFeatureProvider(dictionary: ["pixels": tensor])
    }
}
