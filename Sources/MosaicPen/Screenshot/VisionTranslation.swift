import AppKit
import CoreText
import MosaicCore

/// A screenshot goes to the vision provider once. Coordinates stay local.
/// Match by the original text, never by the reply's row number: the model may
/// skip a caption, combine wrapped rows, or read columns in a different order.
struct VisionTranslation: Sendable {
    struct Pair: Sendable, Equatable {
        let source: String
        let translation: String
    }
    let pairs: [Pair]

    init(_ reply: String, complete: Bool = true) {
        var lines = reply.components(separatedBy: "\n")
        if !complete { lines.removeLast() }
        pairs = lines.compactMap { line in
            let row = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !row.isEmpty else { return nil }
            let fields: [String]
            if row.first == "[", let array = try? JSONDecoder().decode([String].self, from: Data(row.utf8)) {
                fields = array
            } else {
                fields = row.components(separatedBy: "\t")
            }
            let clean = fields.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard clean.count == 2, !clean[0].isEmpty, !clean[1].isEmpty else { return nil }
            return Pair(source: clean[0], translation: clean[1])
        }
    }

    private static func key(_ text: String) -> String {
        text.folding(options: [.widthInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .filter { $0.isLetter || $0.isNumber }
    }

    /// Short labels and numbers require an exact match. For long lines,
    /// allow small OCR errors only when there is a unique close match.
    func aligned(to blocks: [TranslationBlock]) -> [String?] {
        let keys = pairs.map { Self.key($0.source) }
        var available: [String: [Int]] = [:]
        for i in keys.indices.reversed() where !keys[i].isEmpty { available[keys[i], default: []].append(i) }
        let local = blocks.map { Self.key($0.text) }
        var output = [String?](repeating: nil, count: blocks.count)
        var used = Set<Int>()
        func assign(_ i: Int, _ range: ClosedRange<Int>) {
            let joiner = pairs[range.lowerBound].translation.last?.isASCII == true ? " " : ""
            output[i] = range.map { pairs[$0].translation }.joined(separator: joiner)
            used.formUnion(range)
        }
        for i in local.indices {
            if let j = available[local[i]]?.popLast() { assign(i, j...j) }
        }
        for i in local.indices where output[i] == nil && !local[i].isEmpty {
            let key = local[i]
            if blocks[i].rows.count > 1 {
                for j in keys.indices where !used.contains(j) && !keys[j].isEmpty && key.hasPrefix(keys[j]) {
                    var combined = keys[j]
                    for k in (j+1)..<min(keys.count, j + blocks[i].rows.count + 1) {
                        if used.contains(k) { break }
                        combined += keys[k]
                        if combined == key { assign(i, j...k); break }
                        if !key.hasPrefix(combined) { break }
                    }
                    if output[i] != nil { break }
                }
            }
            guard output[i] == nil, key.count >= 10 else { continue }
            let digits = key.filter(\.isNumber)
            // String distance via the standard collection diff, bounded by length.
            let limit = min(12, max(1, key.count / 7))
            var candidate: Int?
            for j in keys.indices where !used.contains(j) && abs(key.count - keys[j].count) <= limit {
                let other = keys[j]
                guard other.filter(\.isNumber) == digits,
                      key.prefix(4) == other.prefix(4) || key.suffix(4) == other.suffix(4),
                      key.count < 768, Array(key).difference(from: Array(other)).count <= limit else { continue }
                if candidate != nil { candidate = nil; break }
                candidate = j
            }
            if let candidate { assign(i, candidate...candidate) }
        }
        return output
    }
}

extension TranslationService {
    /// Render only the already flattened selection. Limit the upload copy,
    /// never the editor image. Long pages are read as consecutive strips in
    /// one request, with a small overlap for glyphs crossing a strip boundary.
    func visionImages(_ image: CGImage) throws -> [Data] {
        guard sendsImage else { throw Problem.message("未开启 AI 识图") }
        let w = image.width, h = image.height, vertical = h >= w
        let length = max(w, h), breadth = min(w, h)
        let long = length > 3072 && length > 2 * breadth
        let count = long ? min(12, (length + 2559) / 2560) : 1
        let step = (length + count - 1) / count
        var images: [Data] = []
        var bytes = 0
        for i in 0..<count {
            try Task.checkCancellation()
            let start = max(0, i * step - 40)
            let end = min(length, (i + 1) * step + 40)
            let region = vertical ? CGRect(x: 0, y: start, width: w, height: end - start)
                                  : CGRect(x: start, y: 0, width: end - start, height: h)
            guard let stripe = count == 1 ? image : image.cropping(to: region) else {
                throw Problem.message("无法读取选区")
            }
            let factor = min(1, 2560.0 / Double(max(stripe.width, stripe.height)),
                             sqrt(2_500_000 / (Double(stripe.width) * Double(stripe.height))))
            let width = max(1, Int((Double(stripe.width) * factor).rounded()))
            let height = max(1, Int((Double(stripe.height) * factor).rounded()))
            // Re-rasterize to avoid embedding source metadata or hidden RGB.
            guard let flat = Raster.make(width, height, draw: { ctx in
                ctx.interpolationQuality = .high
                ctx.draw(stripe, in: CGRect(x: 0, y: 0, width: width, height: height))
            }), let data = ScreenshotOutput.pngData(flat, scale: 1) else {
                throw Problem.message("无法生成识图图片")
            }
            bytes += data.count
            guard bytes <= 32 * 1024 * 1024 else { throw Problem.message("图片过大，请缩小选区") }
            images.append(data)
        }
        return images
    }

    /// A random challenge is only drawn into the PNG, never sent as text.
    static func probeImage(_ digits: String) throws -> CGImage {
        let font = CTFontCreateWithName("Menlo-Bold" as CFString, 54, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: digits, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)
        ]))
        guard let image = Raster.make(288, 112, draw: { ctx in
            ctx.setFillColor(gray: 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: 288, height: 112))
            ctx.textPosition = CGPoint(x: 44, y: 36)
            CTLineDraw(line, ctx)
        }) else { throw Problem.message("无法生成测试图") }
        return image
    }
}
