import CoreGraphics
import Foundation
import NaturalLanguage

/// What 自动识别 found, for the user to confirm. `rect`: original image pixels with the origin
/// at the BOTTOM-left (the same space as strokes).
public struct PrivacySuggestion: Identifiable, Sendable, Equatable, Codable {
    public let id: Int
    public let kind: PrivacyKind
    /// What was read there (shown as the box's tooltip).
    public let text: String
    public let rect: CGRect

    public init(id: Int, kind: PrivacyKind, text: String, rect: CGRect) {
        self.id = id
        self.kind = kind
        self.text = text
        self.rect = rect
    }

    /// Rectangle stroke covering the suggestion (`rect` already includes the margin).
    public func stroke(imageWidth: Int, imageHeight: Int, style: MosaicEffectStyle, granularity: MosaicGranularity, group: Int) -> MosaicStroke {
        MosaicStroke(
            tool: .rectangle,
            rect: rect.intersection(CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight)),
            effectStyle: style,
            granularity: granularity,
            group: group
        )
    }
}

public enum SensitiveDetector {
    public static func detect(in image: CGImage) throws -> [PrivacySuggestion] {
        try RecognizedPage.scan(image, job: .privacy, tile: RecognizedPage.local).masks
    }

    static func suggestions(in lines: [RecognizedTextLine], codes: [SensitiveFinding], size: CGSize) -> [PrivacySuggestion] {
        var found = SensitiveRules.findings(in: lines)
        found += personalNames(in: lines, excluding: found)
        found += codes
        let kept = SensitiveRules.dedupe(found)
        let boxes = paddedBoxes(kept, imageSize: size)
        return kept.enumerated().map { idx, f in
            // Flip to the bottom-left origin used by strokes.
            let r = boxes[idx]
            return PrivacySuggestion(
                id: idx,
                kind: f.kind,
                text: f.text,
                rect: CGRect(x: r.minX, y: size.height - r.maxY, width: r.width, height: r.height)
            )
        }
    }

    /// Glyph centers can miss the outer strokes, especially at the ends of a word.
    /// Match quick capture on Windows and round outwards in source pixels.
    static func paddedBoxes(_ found: [SensitiveFinding], imageSize: CGSize) -> [CGRect] {
        let bounds = CGRect(origin: .zero, size: imageSize)
        var boxes = found.map { f -> CGRect in
            let x = f.kind == .code ? 3 : max(4, f.rect.height * 0.38)
            let y = f.kind == .code ? 3 : max(2, f.rect.height * 0.18)
            return f.rect.insetBy(dx: -x, dy: -y).integral.intersection(bounds)
        }
        // Compare only rows whose original margins can meet. Never take pixels
        // out of either detected region to make room for a cosmetic gap.
        let order = boxes.indices.map { (index: $0, top: boxes[$0].minY) }.sorted { $0.top < $1.top }
        for (offset, entry) in order.enumerated() {
            for other in order.dropFirst(offset + 1) {
                if other.top >= boxes[entry.index].maxY { break }
                let (i, j) = found[entry.index].rect.midY < found[other.index].rect.midY
                    ? (entry.index, other.index) : (other.index, entry.index)
                let bottom = ceil(found[i].rect.maxY), top = floor(found[j].rect.minY)
                guard top >= bottom, boxes[i].intersects(boxes[j]) else { continue }
                let cut = floor((bottom + top) / 2)
                let gap: CGFloat = top - bottom >= 2 ? 1 : 0
                boxes[i].size.height = min(boxes[i].maxY, cut - gap) - boxes[i].minY
                let start = max(boxes[j].minY, cut + gap)
                boxes[j] = CGRect(x: boxes[j].minX, y: start, width: boxes[j].width, height: boxes[j].maxY - start)
            }
        }
        return boxes
    }

    static func tiles(width w: CGFloat, height h: CGFloat) -> [CGRect] {
        guard w >= 1, h >= 1 else { return [] }
        func spans(_ length: CGFloat, limit: CGFloat) -> [(CGFloat, CGFloat)] {
            let size = min(length, limit.rounded())
            let count = max(1, Int(ceil((length - size) / (size * 0.85))) + 1)
            let step = (length - size) / CGFloat(max(1, count - 1))
            return (0..<count).map { ((CGFloat($0) * step).rounded(), size) }
        }
        // A razor-thin selection must not produce thousands of zero-step tiles.
        // Keep ordinary landscape tables intact so a wide header never
        // creates two unrelated column systems.
        let limit = min(2400, max(1440, min(w, h) * 1.5))
        let xs = spans(w, limit: h < w && w > limit * 1.2 ? limit : 2400)
        let ys = spans(h, limit: w <= h && h > limit * 1.2 ? limit : 2400)
        return ys.flatMap { y in xs.map { x in CGRect(x: x.0, y: y.0, width: x.1, height: y.1) } }
    }

    /// People's names in running text that no label points at, from Apple's NaturalLanguage tagger.
    private static func personalNames(in lines: [RecognizedTextLine], excluding found: [SensitiveFinding]) -> [SensitiveFinding] {
        var out: [SensitiveFinding] = []
        let tagger = NLTagger(tagSchemes: [.nameType])
        for line in lines {
            let text = line.text
            guard (text as NSString).length >= 2 else { continue }
            tagger.string = text
            tagger.enumerateTags(
                in: text.startIndex..<text.endIndex,
                unit: .word,
                scheme: .nameType,
                options: [.omitWhitespace, .omitPunctuation, .joinNames]
            ) { tag, range in
                guard tag == .personalName else { return true }
                let name = String(text[range])
                let isCJK = name.unicodeScalars.contains { (0x3400...0x9FFF).contains(Int($0.value)) }
                // The tagger guesses freely in Chinese running text ("签字笔"); keep only what has
                // the shape of a name: a common surname + one or two characters, or two+ Latin words.
                guard !SensitiveRules.notNames.contains(name),
                      isCJK ? SensitiveRules.looksLikeChineseName(name) : name.contains(" ") && name.count <= 40
                else { return true }
                let ns = NSRange(range, in: text)
                guard let rect = SensitiveRules.union(line.glyphs, ns.location, ns.location + ns.length) else { return true }
                if !found.contains(where: { !$0.rect.intersection(rect).isNull }) {
                    out.append(SensitiveFinding(kind: .name, text: name, rect: rect))
                }
                return true
            }
        }
        return out
    }
}
