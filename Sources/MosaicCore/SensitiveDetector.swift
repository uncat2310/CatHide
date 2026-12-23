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

    /// Each finding with a small margin, so the mask covers the letters completely. Where lines sit
    /// close together, neighbouring boxes meet halfway between the lines instead of overlapping.
    static func paddedBoxes(_ found: [SensitiveFinding], imageSize: CGSize) -> [CGRect] {
        let bounds = CGRect(origin: .zero, size: imageSize)
        var boxes = found.map { f -> CGRect in
            let pad = f.kind == .code ? 2 : max(2, f.rect.height * 0.15)
            return f.rect.insetBy(dx: -pad, dy: -pad).intersection(bounds)
        }
        for i in boxes.indices {
            for j in boxes.indices where i != j {
                let a = found[i].rect
                let b = found[j].rect
                // Only a box above another one (top-left origin: smaller y is higher up).
                guard a.midY < b.midY,
                      min(boxes[i].maxX, boxes[j].maxX) > max(boxes[i].minX, boxes[j].minX),
                      boxes[i].maxY > boxes[j].minY,
                      b.midY - a.midY > min(a.height, b.height) * 0.5 else { continue }
                let cut = (a.maxY + b.minY) / 2
                boxes[i].size.height = max(1, min(boxes[i].maxY, cut - 1) - boxes[i].minY)
                let newMinY = max(boxes[j].minY, cut + 1)
                boxes[j] = CGRect(x: boxes[j].minX, y: newMinY, width: boxes[j].width, height: max(1, boxes[j].maxY - newMinY))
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
