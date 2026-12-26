import CoreGraphics
import CoreText
import Foundation

/// Recognition boxes are expressed in Quartz coordinates, in source pixels.
public struct TranslationBlock: Sendable {
    public private(set) var text: String
    public private(set) var rows: [CGRect]
    public private(set) var rect: CGRect

    public init(text: String, rect: CGRect) {
        self.text = text
        self.rect = rect
        rows = [rect]
    }

    /// Keep code fragments and syntax highlighting in the source image.
    /// A word like "print" is translatable in a menu, but not alongside
    /// function calls, operators or other tokens in a code example.
    public static func prose(_ lines: [Self]) -> [Self] {
        let syntax: Set<String> = [
            "def", "if", "else", "elif", "then", "for", "while", "return", "end", "print", "break",
            "continue", "function", "var", "let", "const", "import", "class", "try", "catch", "throw",
            "true", "false", "null", "None", "True", "False", "self", "void", "public", "private",
        ]
        func code(_ word: String) -> Bool {
            guard word.count < 100, word.allSatisfy(\.isASCII) else { return false }
            if word.hasSuffix(";") || word.contains("=>") || word.hasPrefix("#include") { return true }
            if let paren = word.firstIndex(of: "("), word.hasSuffix(")") {
                let name = word[..<paren].trimmingCharacters(in: .whitespaces)
                return !name.isEmpty && name.first?.isLowercase == true && !name.contains(" ")
            }
            return word.contains(" == ") || word.contains(" = ")
                || (!word.contains(" ") && word.contains("+") && !word.hasSuffix("+"))
        }
        // A title-cased product name repeated in running text (and often
        // printed next to a logo) must not become an unrelated dictionary word.
        var names: [Substring: Int] = [:]
        var propertyColumns: [Int: Int] = [:]
        for line in lines {
            if line.text.contains(" ") {
                for word in line.text.split(whereSeparator: { !$0.isLetter }) where word.first?.isUppercase == true {
                    names[word, default: 0] += 1
                }
            } else if line.text.contains("-"), line.text.allSatisfy({ $0.isLowercase || $0 == "-" }) {
                propertyColumns[Int(line.rect.minX / 12), default: 0] += 1
            }
        }
        var anchors: [CGRect] = []
        let prose = lines.filter {
            if !code($0.text) { return true }
            anchors.append($0.rect)
            return false
        }
        let filtered = prose.filter { line in
            let word = line.text
            if lines.count > 8, word.utf8.count == 1 { return false }
            if word.count >= 4, names[word[...], default: 0] >= 3, word.first?.isUppercase == true,
               !["This", "That", "When", "From", "With", "More"].contains(word) { return false }
            if word.allSatisfy({ $0.isLowercase || $0 == "-" || $0 == "*" }) {
                let x = Int(line.rect.minX / 12)
                if (x-1...x+1).reduce(0, { $0 + propertyColumns[$1,default: 0] }) >= 4 { return false }
            }
            guard syntax.contains(line.text) else { return true }
            let box = line.rect
            return !anchors.contains {
                let h = max(box.height, $0.height)
                return abs(box.midY - $0.midY) < 6 * h && abs(box.midX - $0.midX) < 10 * h
            }
        }
        // The detector may split the last one or two words off a long
        // line. Reconnect only overlapping neighbours on the same baseline.
        var joined: [Self] = []
        var neighbours = RowBands(filtered, heights: 3, rect: \.rect)
        for line in filtered.sorted(by: { $0.rect.minX < $1.rect.minX }) {
            let r = line.rect
            if line.text.first?.isLowercase == true,
               let i = neighbours.last(near: r, matching: { i in
                   let p = joined[i].rect, h = max(r.height, p.height)
                   let gap = r.minX - p.maxX
                   return gap >= -0.55 * h && gap <= h * 0.18 && p.width > 8 * h
                       && abs(p.midY - r.midY) < h * 0.2 && abs(p.height - r.height) < h * 0.4
                       && joined[i].text.last?.isLetter == true
               }) {
                let previous = joined[i]
                joined[i] = Self(text: previous.text + " " + line.text, rect: previous.rect.union(r))
                neighbours.add(i, joined[i].rect, replacing: previous.rect)
            } else {
                neighbours.add(joined.count, r)
                joined.append(line)
            }
        }
        return paragraphs(joined)
    }

    /// Join wrapped prose only. Keep labels, headings with a different type size,
    /// table cells and neighbouring columns independently addressable.
    public static func paragraphs(_ input: [Self]) -> [Self] {
        var output: [Self] = []
        var neighbours = RowBands(input, heights: 3, rect: \.rect)
        // Anchor each baseline before sorting it from left to right. Using a
        // tolerance in the sort comparator itself would not be transitive.
        var ordered = input.sorted { $0.rect.midY > $1.rect.midY }
        var start = 0
        while start < ordered.count {
            let anchor = ordered[start].rect
            var end = start + 1
            while end < ordered.count {
                let next = ordered[end].rect
                guard anchor.midY - next.midY <= min(anchor.height, next.height) / 2 else { break }
                end += 1
            }
            if end > start + 1 { ordered[start..<end].sort { $0.rect.minX < $1.rect.minX } }
            start = end
        }
        for original in ordered {
            var line = original
            var r = line.rect
            guard r.width > 0, r.height > 0 else { continue }
            // Superscripts can make the detector include the line above in
            // a short trailing fragment. Keep its centre and match the peer.
            if line.rows.count == 1, r.width < 3 * r.height,
               let i = neighbours.last(near: r, matching: { index in
                   guard let peer = output[index].rows.last else { return false }
                   return peer.height * 1.45 < r.height && abs(peer.minX - r.minX) < peer.height * 0.55
                       && peer.midY - r.midY > peer.height * 0.6 && peer.intersects(r)
               }), let peer = output[i].rows.last {
                r.origin.y = r.midY - peer.height / 2
                r.size.height = peer.height
                line = Self(text: original.text, rect: r)
            }
            let candidate = neighbours.last(near: r) { index in
                guard let p = output[index].rows.last else { return false }
                let h = p.height
                return p.minY >= r.maxY - h * 0.24 && p.minY - r.maxY < h * 0.78
                    && abs(p.minX - r.minX) < h * 0.48 && abs(h - r.height) < h * 0.19
                    && p.width >= h * 9 && r.width > h * 2
                    && output[index].text.prefix(12).count == 12
                    && !".。!?！？:：".contains(output[index].text.last ?? " ")
                    && !line.text.hasPrefix("•")
            }
            guard let i = candidate else {
                neighbours.add(output.count, line.rows.last ?? r)
                output.append(line)
                continue
            }
            neighbours.add(i, line.rows.last ?? r, replacing: output[i].rows.last)
            if output[i].text.last?.isASCII == true && line.text.first?.isASCII == true { output[i].text += " " }
            output[i].text += line.text
            output[i].rows.append(contentsOf: line.rows)
            output[i].rect = output[i].rect.union(line.rect)
        }
        return normalizedCounters(output)
    }

    public static func cleanLabels(_ input: [Self]) -> [Self] {
        let labels = input.map { item -> Self in
            guard item.text.hasPrefix("\\ "), item.text.count <= 28,
                  item.text.dropFirst(2).allSatisfy(\.isLetter) else { return item }
            let r = item.rect
            let peers = input.filter {
                let other = $0.rect
                return $0.text.first?.isLetter == true && abs(other.midY - r.midY) < 5 * r.height
                    && abs(other.height - r.height) < r.height * 0.4
                    && abs(other.minX - r.minX) < r.height * 1.8
            }
            guard peers.count >= 2 else { return item }
            return Self(text: String(item.text.dropFirst(2)), rect: r)
        }
        return normalizedCounters(labels)
    }

    static func normalizedCounters(_ output: [Self]) -> [Self] {
        // OCR can read a standalone bold zero as "O". Correct only a short
        // count label in a column with a nearby, unambiguous numeric sibling.
        // Leave prose, identifiers and the original table OCR untouched.
        return output.map { block in
            guard block.rows.count == 1, block.text.hasPrefix("O "),
                  Self.countLabels.contains(block.text.dropFirst(2).lowercased()) else { return block }
            let r = block.rect
            let sibling = output.contains { other in
                guard other.rows.count == 1, other.text.first?.isNumber == true else { return false }
                let label = other.text.drop(while: { $0.isNumber })
                guard label.first == " ", Self.countLabels.contains(label.dropFirst().lowercased()) else { return false }
                let a = other.rect
                let h = max(a.height, r.height)
                return abs(a.minX - r.minX) < h * 0.45 && min(a.height, r.height) >= h * 0.6
                    && abs(a.midY - r.midY) <= h * 5 && !a.intersects(r)
            }
            return sibling ? Self(text: "0" + block.text.dropFirst(), rect: r) : block
        }
    }

    private static let countLabels: Set<String> = [
        "stars", "watching", "watchers", "forks", "followers", "following", "views", "likes",
        "comments", "replies", "shares", "issues", "commits", "downloads", "contributors", "items",
    ]

    /// Only put back an unambiguous leading counter. Never invent replacements for other numbers.
    public func preservingCounter(in value: String) -> String {
        let number = text.prefix(while: { $0.isNumber })
        let translated = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !number.isEmpty, text.dropFirst(number.count).first?.isWhitespace == true,
              !text.dropFirst(number.count).contains(where: \.isNumber),
              !translated.isEmpty, !translated.contains(where: \.isNumber) else { return translated }
        return String(number) + " " + translated
    }
}

public enum TranslationLayout {
    private struct ColorSample: Hashable {
        let r: CGFloat, g: CGFloat, b: CGFloat
        var luminance: CGFloat { r * 0.299 + g * 0.587 + b * 0.114 }
        var color: CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: 1) }
        func distance(to other: Self) -> CGFloat {
            max(abs(r - other.r), abs(g - other.g), abs(b - other.b))
        }
    }

    private struct Patch {
        let rect: CGRect
        let wipe: CGRect
        let keptCounter: Bool
        let ink: ColorSample
        let top: ColorSample
        let bottom: ColorSample
        let bold: Bool
        let available: CGFloat
        let typeSize: CGFloat
    }

    /// Sample the unmodified image. Stop at any rule, icon, change of surface or adjacent text.
    private static func sample(_ box: CGRect, counter: Int, in ctx: CGContext) -> Patch? {
        let width = ctx.width, height = ctx.height, pitch = ctx.bytesPerRow
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let rect = box.integral.intersection(bounds)
        guard rect.width >= 1, rect.height >= 1,
              let bytes = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        var x0 = Int(rect.minX)
        let x1 = Int(rect.maxX), y0 = Int(rect.minY), y1 = Int(rect.maxY)
        func pixel(_ x: Int, _ y: Int) -> ColorSample {
            let j = (height - 1 - min(height - 1, max(0, y))) * pitch + 4 * x
            return ColorSample(r: CGFloat(bytes[j]) / 255, g: CGFloat(bytes[j+1]) / 255, b: CGFloat(bytes[j+2]) / 255)
        }
        let dx = max(1, (x1-x0)/72)
        func edge(_ y: Int) -> ColorSample {
            let values = stride(from: x0, to: x1, by: dx).map { pixel($0, y) }.sorted { $0.luminance < $1.luminance }
            return values[values.count/2]
        }
        let dy = max(1, (y1-y0)/32)
        var samples: [ColorSample] = []
        samples.reserveCapacity(((x1-x0+dx-1)/dx) * ((y1-y0+dy-1)/dy))
        for y in stride(from: y0, to: y1, by: dy) {
            for x in stride(from: x0, to: x1, by: dx) { samples.append(pixel(x,y)) }
        }
        samples.sort { $0.luminance < $1.luminance }
        let bg = samples[samples.count/2]
        var ink = bg.luminance > 0.5 ? samples[samples.count/25] : samples[samples.count-1-samples.count/25]
        if ink.distance(to: bg) < 0.26 {
            let white: CGFloat = bg.luminance < 0.5 ? 1 : 0
            ink = ColorSample(r: white, g: white, b: white)
        }
        let contrast = ink.distance(to: bg), threshold = contrast * 0.65
        let weight = samples.reduce(0) { $0 + ($1.distance(to: bg) > threshold ? 1 : 0) }
        // The OCR box sometimes clips descenders and the last antialiased column.
        // Extend only over ink touching that edge. Stop at whitespace or a long rule.
        let margin = min(5, max(1, Int((rect.height * 0.14).rounded())))
        func partOfGlyph(_ c: ColorSample) -> Bool {
            c.distance(to: bg) > 0.045 && c.distance(to: ink) < contrast
        }
        var textRows = y0..<y1
        func hasInk(_ x: Int) -> Bool { textRows.contains { partOfGlyph(pixel(x,$0)) } }
        // OCR padding can include the right rim of a radio button. A
        // control continues outside the box, with a clear gap before text.
        // Trimming all labels by character estimates clips wide initials.
        let reach = max(3, (y1 - y0) / 4)
        if x0 >= reach, hasInk(x0), hasInk(x0 - 1), hasInk(x0 - reach),
           let end = (x0..<min(x1, x0 + reach)).first(where: { !hasInk($0) }),
           let body = (end..<min(x1, x0 + 3 * reach)).first(where: hasInk),
           body - end >= max(2, (y1 - y0) / 8) {
            x0 = body - 1
        }
        func hasInkOnRow(_ y: Int) -> Bool {
            let count = (x0..<x1).reduce(0) { $0 + (partOfGlyph(pixel($1,y)) ? 1 : 0) }
            return count > 0 && count * 4 < (x1-x0) * 3
        }
        // Detectors pad short labels generously. Estimate the cap height from
        // the visible glyphs, never from that padding or a neighbouring rule.
        let mid = (y0 + y1) / 2
        let inkRows = textRows.filter(hasInkOnRow)
        if let pivot = inkRows.indices.min(by: { abs(inkRows[$0] - mid) < abs(inkRows[$1] - mid) }) {
            var a = pivot, b = pivot
            let gap = max(2, (y1-y0) / 9)
            while a > 0, inkRows[a] - inkRows[a-1] <= gap { a -= 1 }
            while b < inkRows.count-1, inkRows[b+1] - inkRows[b] <= gap { b += 1 }
            if inkRows[b] - inkRows[a] >= (y1-y0) / 4 {
                textRows = inkRows[a]..<(inkRows[b] + 1)
            }
        }
        var left = x0, last = x1, low = textRows.lowerBound, high = textRows.upperBound
        // Do not extend the wipe onto neighbouring icons or control edges.
        func canExtend(_ x: Int) -> Bool {
            let hits = textRows.reduce(0) { $0 + (partOfGlyph(pixel(x,$1)) ? 1 : 0) }
            return hits > 0 && hits * 10 < textRows.count * 9
        }
        if canExtend(x0) {
            while left > max(x0-margin,0), canExtend(left-1) { left -= 1 }
        }
        if canExtend(x1-1) {
            while last < min(x1+margin,width), canExtend(last) { last += 1 }
        }
        if low == y0, hasInkOnRow(y0) {
            while low > max(0,y0-margin), hasInkOnRow(low-1) { low -= 1 }
        }
        if high == y1, hasInkOnRow(y1-1) {
            while high < min(height,y1+margin), hasInkOnRow(high) { high += 1 }
        }
        // Preserve the original, often heavier, digits of counters. Only split
        // at a real inter-word gap close to the expected width of the number.
        // Detection boxes can include a different amount of leading whitespace
        // in every row. Anchor to the first painted column of the source.
        let inset = max(1, Int(rect.height * 0.48))
        let anchor = (x0..<min(x1, x0 + inset)).first(where: hasInk) ?? x0
        var start = anchor
        var keptCounter = false
        if counter > 0 {
            let h = rect.height
            let lo = anchor + Int(h * 0.34 * CGFloat(counter))
            let hi = min(x1, anchor + Int(h * (0.85 * CGFloat(counter) + 0.54)))
            var gap = 0
            if lo < hi {
                for x in lo..<hi {
                    if !hasInk(x) { gap += 1; continue }
                    if gap >= max(2, Int(h * 0.16)), x - gap > anchor,
                       (anchor..<(x - gap)).contains(where: hasInk) {
                        start = x
                        left = x
                        keptCounter = true
                        break
                    }
                    gap = 0
                }
            }
        }
        let wipe = CGRect(x:left, y:low, width:last-left, height:high-low)
        // A padded OCR box may span a whole toolbar. Sample beside the glyphs
        // being replaced so the neighbouring page doesn't bleed into the bar.
        let top = edge(high), bottom = edge(low - 1)
        let above = top.distance(to: bg) < 0.12 ? top : bg
        let below = bottom.distance(to: bg) < 0.12 ? bottom : bg
        let inkHeight = CGFloat(high - low)
        // OCR includes vertical padding. Estimate weight over the glyph band,
        // limiting the correction for a line made up of punctuation.
        let band = min(rect.height, max(inkHeight, rect.height * 0.70))
        let bold = CGFloat(weight) * rect.height > CGFloat(samples.count) * band * 0.31
        let typeSize = min(rect.height * 0.80, max(rect.height * 0.52, inkHeight * 1.14))
        let layout = CGRect(x:CGFloat(start), y:CGFloat(low) + (inkHeight - rect.height) / 2,
                            width:CGFloat(x1-start), height:rect.height)
        var right = last
        let limit = min(width, x1 + Int(min(rect.width * 0.6, rect.height * 4)))
        outer: while right < limit {
            for y in stride(from: y0, to: y1, by: max(1, (y1-y0)/48)) {
                if pixel(right, y).distance(to: bg) > 0.10 { break outer }
            }
            right += 1
        }
        return Patch(rect: layout, wipe: wipe, keptCounter: keptCounter, ink: ink, top: above, bottom: below,
                     bold: bold,
                     available: max(layout.width, CGFloat(right - start) - rect.height * 0.28), typeSize: typeSize)
    }

    private struct LabelKey: Hashable {
        let text: String
        let size, width, height: CGFloat
        let bold: Bool
        let ink: ColorSample
    }

    private struct Placement {
        let line: CTLine
        let bounds: CGRect
        let clip: CGRect

        func draw(in ctx: CGContext, centered: Bool) {
            ctx.saveGState()
            ctx.clip(to: clip)
            ctx.textPosition = CGPoint(x: centered ? clip.midX - bounds.midX : clip.minX - bounds.minX,
                                       y: clip.midY - bounds.midY)
            CTLineDraw(line, ctx)
            ctx.restoreGState()
        }
    }

    private static func fit(_ text: String, patches: [Patch], centered: Bool, labelSize: CGFloat?,
                            cache: inout [LabelKey: Placement]) -> [Placement] {
        guard let first = patches.first else { return [] }
        let height = patches.reduce(first.rect.height) { min($0, $1.rect.height) }
        let weight = first.bold ? "HelveticaNeue-Bold" : "HelveticaNeue"
        let string = text.replacingOccurrences(of: "\n", with: " ") as NSString
        var size = min(height * 0.9, labelSize ?? patches.reduce(first.typeSize) { min($0, $1.typeSize) })
        // Short repeated labels can reuse a shaped line within this image. Never
        // reuse the origin (or share the cache across renders).
        let single = patches.count == 1 && !centered
        let key = single && string.length <= 64
            ? LabelKey(text: text, size: size, width: first.available, height: height,
                       bold: first.bold, ink: first.ink) : nil
        if let key, let item = cache[key] {
            return [Placement(line: item.line, bounds: item.bounds,
                              clip: CGRect(origin: first.rect.origin, size: item.clip.size))]
        }
        while size >= 1 {
            let font = CTFontCreateWithName(weight as CFString, size, nil)
            let source = NSAttributedString(string: string as String, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): patches[0].ink.color
            ])
            let typesetter = CTTypesetterCreateWithAttributedString(source)
            var lines: [Placement] = []
            var start = 0
            for patch in patches {
                let rect = patch.rect
                let width = single ? patch.available : rect.width
                var count = CTTypesetterSuggestLineBreak(typesetter, start, width)
                if count == 0 { count = CTTypesetterSuggestClusterBreak(typesetter, start, width) }
                guard count > 0 else { break }
                let line = CTTypesetterCreateLine(typesetter, CFRange(location: start, length: count))
                let ink = CTLineGetBoundsWithOptions(line, [.useGlyphPathBounds])
                guard ink.width <= width + 0.5, ink.height <= rect.height + 0.5 else { break }
                let area = CGRect(x: rect.minX, y: rect.minY, width: width, height: rect.height)
                lines.append(Placement(line: line, bounds: ink, clip: area))
                start += count
                if start == string.length {
                    if let key, cache.count < 256 { cache[key] = lines[0] }
                    return lines
                }
            }
            size *= 0.92
        }
        return []
    }

    // Adjacent columns share labels. Search the sorted heights for the middle
    // peer within ±20%, including the boundary even for fractional OCR boxes.
    private static func labelSize(_ height: CGFloat, in peers: [CGFloat]) -> CGFloat? {
        guard peers.count >= 3 else { return nil }
        let limit = height * 0.20
        func boundary(_ before: (CGFloat) -> Bool) -> Int {
            var lo = 0, hi = peers.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if before(peers[mid]) { lo = mid + 1 } else { hi = mid }
            }
            return lo
        }
        let first = boundary { height - $0 > limit }
        let end = boundary { $0 - height <= limit }
        return end - first >= 3 ? peers[(first + end) / 2] * 0.69 : nil
    }

    public static func paint(_ values: [String], blocks: [TranslationBlock], over image: CGImage) -> CGImage? {
        guard values.count == blocks.count, image.width <= 134_217_728 / image.height,
              let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let heights = blocks.flatMap(\.rows).map(\.height).sorted()
        let normal = heights.isEmpty ? 0 : heights[heights.count/2]
        var leadingEdges: [Int:Int] = [:]
        var labels: [Int:[CGFloat]] = [:]
        let tolerance = max(2, normal * 0.25)
        for block in blocks {
            let x = block.rect.minX / tolerance
            guard abs(x) <= CGFloat(image.width), block.rect.height.isFinite else { return nil }
            let edge = Int(x)
            let label = block.rows.count == 1 && block.text.count < 28
            for k in (edge - 1)...(edge + 1) {
                leadingEdges[k, default: 0] += 1
                if label { labels[k, default: []].append(block.rect.height) }
            }
        }
        for key in labels.keys { labels[key]?.sort() }
        var repairs: [Patch] = []
        var placements: [(Placement, Bool)] = []
        var cache: [LabelKey: Placement] = [:]
        for (block, raw) in zip(blocks, values) {
            if Task.isCancelled { return nil }
            var text = block.preservingCounter(in: raw)
            guard text != block.text, !text.isEmpty else { continue }
            let prefix = block.text.prefix(while: { !$0.isWhitespace })
            let number = !prefix.isEmpty && prefix.allSatisfy(\.isNumber)
            let split = block.rows.count == 1 && number
                && prefix.count < block.text.count && text.hasPrefix(prefix)
                && text.dropFirst(prefix.count).first?.isNumber == false
            let patches = block.rows.compactMap { sample($0, counter: split ? prefix.count : 0, in: ctx) }
            guard patches.count == block.rows.count else { return nil }
            if patches[0].keptCounter {
                text = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            }
            let edge = Int(block.rect.minX / tolerance)
            let aligned = leadingEdges[edge, default: 0] > 1
            let centered = !aligned && !split && abs(block.rect.midX - CGFloat(image.width) / 2) < normal * 0.4
                && block.rect.width < CGFloat(image.width) * 0.8
            // A column can contain both short labels and heavier section headings.
            // Keep the headings' measured size rather than the body-text median.
            let label = aligned && !patches[0].bold && block.rows.count == 1 && block.text.count < 28
                ? labelSize(block.rect.height, in: labels[edge] ?? []) : nil
            let lines = fit(text, patches: patches, centered: centered, labelSize: label, cache: &cache)
            guard !lines.isEmpty else { return nil }
            repairs += patches
            for line in lines { placements.append((line, centered)) }
        }
        for patch in repairs {
            let r = patch.wipe
            ctx.saveGState()
            ctx.clip(to: r)
            if patch.top.distance(to: patch.bottom) < 0.004 {
                ctx.setFillColor(patch.top.color)
                ctx.fill(r)
            } else if let gradient = CGGradient(colorsSpace: ctx.colorSpace,
                                         colors: [patch.bottom.color,patch.top.color] as CFArray, locations: nil) {
                ctx.drawLinearGradient(gradient, start: CGPoint(x: r.midX, y: r.minY),
                                       end: CGPoint(x: r.midX, y: r.maxY), options: [])
            }
            ctx.restoreGState()
        }
        ctx.textMatrix = .identity
        for (line, centered) in placements { line.draw(in: ctx, centered: centered) }
        return ctx.makeImage()
    }
}

extension TranslationLayout {
    public static func render(_ values: [String], blocks: [TranslationBlock], over image: CGImage) async -> CGImage? {
        paint(values, blocks: blocks, over: image)
    }
}
