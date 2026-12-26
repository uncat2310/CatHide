import CoreGraphics
import Foundation

/// Coordinates are deskewed for layout only. The text stays in the original
/// image coordinate space for overlay, redaction and copying.
struct OCRTable {
    var rows: [[String]] = []
    /// Pixel intervals in the source tile, top down. Identical values in
    /// separate rows must never be lost where two scans overlap.
    var rowFrames: [CGRect] = []
    var review: [TableCell: String] = [:]

    private struct Entry {
        let rect: CGRect
        let text: String
        let confidence: [UInt8]
    }

    private struct Rule {
        let start: Int
        var trace: [Int]
        var next = -1
        var last: Int { trace.last! }
        var end: Int { start + trace.count - 1 }
        var middle: CGFloat { CGFloat(trace[trace.count / 2]) }

        func crosses(_ x: CGFloat, before y: CGFloat, margin: CGFloat, extend: Bool) -> Bool {
            if x >= CGFloat(start) - margin, x <= CGFloat(end) + margin {
                return CGFloat(trace[max(0, min(trace.count - 1, Int(x) - start))]) < y
            }
            // Intersections can interrupt a border. Extend its local tangent,
            // except through a centred label spanning both sides of the border.
            guard extend else { return false }
            let left = x < CGFloat(start)
            let n = max(1, min(80, trace.count / 2))
            let i = left ? 0 : trace.count - 1, j = i + (left ? n : -n)
            let slope = CGFloat(trace[j] - trace[i]) / CGFloat(j - i)
            return y > CGFloat(trace[i]) + slope * (x - CGFloat(start + i)) + margin
        }
    }

    private struct Grid {
        let image: CGContext
        let pixels: UnsafePointer<UInt8>
        let transform: CGAffineTransform
        let scale: CGFloat

        init?(_ source: CGImage, angle: CGFloat) {
            let w = CGFloat(source.width), h = CGFloat(source.height)
            let r = CGRect(x: 0, y: 0, width: w, height: h)
            let turn = CGAffineTransform(rotationAngle: -angle)
            let bounds = r.applying(turn)
            let s = min(1, 1664 / max(bounds.width, bounds.height))
            scale = s
            transform = turn.concatenating(CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))
                .concatenating(CGAffineTransform(scaleX: s, y: s))
            let width = Int(ceil(bounds.width * s)), height = Int(ceil(bounds.height * s))
            guard let gray = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                       bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                       bitmapInfo: CGImageAlphaInfo.none.rawValue), let base = gray.data else { return nil }
            gray.setFillColor(gray: 1, alpha: 1)
            gray.fill(CGRect(x: 0, y: 0, width: width, height: height))
            gray.translateBy(x: 0, y: CGFloat(height))
            gray.scaleBy(x: 1, y: -1)
            gray.concatenate(transform)
            gray.translateBy(x: 0, y: h)
            gray.scaleBy(x: 1, y: -1)
            gray.draw(source, in: r)
            image = gray
            pixels = UnsafePointer(base.assumingMemoryBound(to: UInt8.self))
        }

        /// Trace thin contrast peaks instead of relying on a whole-row sum.
        /// A rule may tilt or curve, stop at a merged cell, or cross a gutter.
        var hasDenseTexture: Bool {
            // High-frequency texture in both directions can connect into
            // fictitious rules. Use text alignment alone on those backgrounds.
            let w = image.width, h = image.height
            guard min(w, h) >= 128 else { return false }
            defer { withExtendedLifetime(image) {} }
            var noisy = 0, samples = 0
            for y in stride(from: 2, to: h - 2, by: max(3, h / 64)) {
                for x in stride(from: 2, to: w - 2, by: max(3, w / 64)) {
                    let point = pixels + (y * w + x)
                    let value = Int(point[0])
                    if abs(value - Int(point[1])) > 55 && abs(value - Int(point[w])) > 55 { noisy += 1 }
                    samples += 1
                }
            }
            return noisy * 7 > samples
        }

        func rules(horizontal: Bool, span: CGFloat, font: CGFloat) -> [Rule] {
            let length = horizontal ? image.width : image.height
            let depth = horizontal ? image.height : image.width
            guard depth > 8, length > 12 else { return [] }
            let along = horizontal ? 1 : image.width
            let across = horizontal ? image.width : 1
            let minimum = max(16, Int(max(font * 2.3, span * 0.41)))
            var finished: [Rule] = [], active: [Rule] = []
            // A peak can extend only a trace ending within two pixels.
            // Bucket the previous endpoints, preserving the oldest-first
            // matching order even when several traces end in one bucket.
            var heads = Array(repeating: -1, count: depth)
            defer { withExtendedLifetime(image) {} }
            var peaks: [Int] = []
            for t in 0..<length {
                peaks.removeAll(keepingCapacity: true)
                let column = pixels + t * along
                var first = -1
                for z in 3..<(depth - 3) {
                    let p = column + z * across
                    let a = Int(p[-3 * across]) - Int(p[0]), b = Int(p[3 * across]) - Int(p[0])
                    if (a > 20 && b > 20) || (a < -20 && b < -20) || (horizontal && abs(Int(p[-across]) - Int(p[0])) > 116) {
                        if first < 0 { first = z }
                    } else if first >= 0 {
                        peaks.append((first + z - 1) / 2)
                        first = -1
                    }
                }
                heads.withUnsafeMutableBufferPointer { $0.update(repeating: -1) }
                for i in active.indices.reversed() {
                    let end = active[i].last
                    active[i].next = heads[end]
                    heads[end] = i
                }
                for z in peaks {
                    var i = active.count
                    for pos in (z - 2)...(z + 2) where heads[pos] >= 0 {
                        i = min(i, heads[pos])
                    }
                    if i < active.count {
                        heads[active[i].last] = active[i].next
                        let gap = t - active[i].end
                        for _ in 0..<gap { active[i].trace.append(z) }
                    } else {
                        active.append(Rule(start: t, trace: [z]))
                    }
                }
                active.removeAll { rule in
                    guard rule.end + 9 < t || t == length - 1 else { return false }
                    if rule.trace.count >= minimum { finished.append(rule) }
                    return true
                }
            }
            var chosen: [Rule] = []
            for rule in finished.sorted(by: { $0.trace.count > $1.trace.count }) {
                if chosen.allSatisfy({ abs($0.middle - rule.middle) > max(4, font * 0.36) }) { chosen.append(rule) }
            }
            return chosen.sorted { $0.middle < $1.middle }
        }
    }

    init() {}

    init(image: CGImage, lines: [OCRRun]) {
        guard lines.count >= 4 else { return }
        let angles = lines.map(\.frame.angle).filter { abs($0) <= .pi / 4 }.sorted()
        let angle = angles.isEmpty ? 0 : angles[angles.count / 2]
        guard let grid = Grid(image, angle: abs(angle) < 0.025 ? 0 : angle) else { return }
        let entries = lines.compactMap { run -> Entry? in
            let text = run.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let mid = CGPoint(x: run.rect.midX, y: run.rect.midY).applying(grid.transform)
            let w = run.frame.width * grid.scale, h = run.frame.height * grid.scale
            return Entry(rect: CGRect(x: mid.x - w / 2, y: mid.y - h / 2, width: w, height: h), text: text, confidence: run.confidence)
        }
        guard entries.count >= 4 else { return }
        let extent = entries.reduce(CGRect.null) { $0.union($1.rect) }
        let h = entries.map(\.rect.height).sorted()[entries.count / 2]
        func separators(horizontal: Bool) -> [Rule] {
            grid.rules(horizontal: horizontal, span: horizontal ? extent.width : extent.height, font: h).filter { rule in
                var before = false, after = false
                for item in entries {
                    let x = horizontal ? item.rect.midX : item.rect.midY
                    let y = horizontal ? item.rect.midY : item.rect.midX
                    guard x >= CGFloat(rule.start), x <= CGFloat(rule.end) else { continue }
                    let d = y - CGFloat(rule.trace[Int(x) - rule.start])
                    if d < -h * 0.25 { before = true }
                    if d > h * 0.25 { after = true }
                    if before && after { return true }
                }
                return false
            }
        }
        let textured = grid.hasDenseTexture
        let horizontal = textured ? [] : separators(horizontal: true)
        let vertical = textured ? [] : separators(horizontal: false)
        func index(_ rules: [Rule], _ x: CGFloat, _ y: CGFloat, extend: Bool = true) -> Int {
            if let i = rules.lastIndex(where: { $0.crosses(x, before: y, margin: h * 0.24, extend: extend) }) { return i + 1 }
            return 0
        }
        func textRows(_ items: [Entry]) -> [[Entry]] {
            var rows: [[Entry]] = []
            for item in items.sorted(by: { $0.rect.midY < $1.rect.midY }) {
                if let previous = rows.last?.first, item.rect.midY - previous.rect.midY <= h * 0.57 {
                    rows[rows.count - 1].append(item)
                } else { rows.append([item]) }
            }
            return rows
        }
        var bands: [[Entry]]
        if horizontal.count >= 2 {
            let grouped = Dictionary(grouping: entries) { index(horizontal, $0.rect.midX, $0.rect.midY) }
            bands = grouped.keys.sorted().compactMap { grouped[$0] }
            // Underlined section titles can look like a ruled table. Split only
            // when several sections have repeated, populated baselines. Keep
            // real grid cells and one-off wrapped values intact.
            if vertical.isEmpty {
                let sections = bands.map(textRows)
                let repeated = sections.lazy.filter { section in
                    section.lazy.filter { $0.count >= 2 }.prefix(2).count == 2
                }
                if repeated.prefix(2).count == 2 { bands = sections.flatMap { $0 } }
            }
        } else {
            bands = textRows(entries)
        }
        guard bands.count >= 2 else { return }
        for i in bands.indices { bands[i].sort { $0.rect.minX < $1.rect.minX } }
        var coordinates: [[Int]] = []
        if !vertical.isEmpty {
            coordinates = bands.map { row in row.map { index(vertical, $0.rect.midY, $0.rect.midX, extend: row.count > 1) } }
        } else {
            // The uppermost complete row supplies column positions. A missing
            // value never shifts the remaining cells towards the left.
            let anchors = bands.map { row in
                row.reduce(into: [Entry]()) { out, item in
                    if let last = out.last, abs(last.rect.minX - item.rect.minX) < h * 0.65 { return }
                    out.append(item)
                }
            }
            guard let template = anchors.max(by: { $0.count < $1.count }), template.count >= 2 else { return }
            func distance(_ r: CGRect, _ s: CGRect) -> CGFloat {
                min(abs(r.minX - s.minX), abs(r.maxX - s.maxX), abs(r.midX - s.midX))
            }
            var consistent = 0
            for row in bands {
                var matches = Set<Int>()
                var result: [Int] = []
                for cell in row {
                    guard let col = template.indices.min(by: {
                        distance(cell.rect, template[$0].rect) < distance(cell.rect, template[$1].rect)
                    }) else { continue }
                    if distance(cell.rect, template[col].rect) < h * 0.78 { matches.insert(col) }
                    result.append(col)
                }
                if matches.count >= 2 { consistent += 1 }
                coordinates.append(result)
            }
            guard consistent >= 2, consistent * 2 >= bands.count else { return }
        }
        let columns = coordinates.joined()
        guard let start = columns.min(), let end = columns.max(), end > start, end - start < 256,
              (end - start + 1) * bands.count <= 200_000 else { return }
        var cells = Array(repeating: Array(repeating: [Entry](), count: end - start + 1), count: bands.count)
        for r in bands.indices {
            for (item, column) in zip(bands[r], coordinates[r]) {
                cells[r][column - start].append(item)
            }
        }
        let data = cells.map { row in row.map { cell in
            cell.sorted { $0.rect.midY < $1.rect.midY }.map(\.text).joined(separator: " ")
        } }
        guard ResultLayout.isTable(data) else { return }
        rows = data
        let original = grid.transform.inverted()
        rowFrames = bands.map { band in
            let r = band.reduce(CGRect.null) { $0.union($1.rect) }
            return CGRect(x: extent.midX, y: r.minY, width: 1, height: r.height).applying(original)
        }
        checkIdentifiers(cells, grid: grid)
    }

    /// Compare isolated letterforms only within the same column and size.
    /// Retain the original value at the exact cell, even for duplicate codes.
    private struct Glyph {
        let width: Int
        let height: Int
        let bits: [UInt16]
        let stem: Bool

        func distance(to g: Glyph) -> Int {
            zip(bits, g.bits).reduce(4 * abs(width - g.width)) { $0 + ($1.0 ^ $1.1).nonzeroBitCount }
        }
    }

    private static func segment(_ entry: Entry, on grid: Grid) -> [Glyph]? {
        defer { withExtendedLifetime(grid.image) {} }
        let area = entry.rect.integral.intersection(CGRect(x: 0, y: 0, width: grid.image.width, height: grid.image.height))
        let n = entry.text.utf8.count
        guard area.width > CGFloat(n), area.height > 8, area.width * area.height < 150_000 else { return nil }
        let xs = Int(area.minX)..<Int(area.maxX), ys = Int(area.minY)..<Int(area.maxY)
        let stride = grid.image.width
        func pixel(_ x: Int, _ y: Int) -> Int { Int(grid.pixels[y * stride + x]) }
        let bg = [pixel(xs.lowerBound, ys.lowerBound), pixel(xs.lowerBound, ys.upperBound - 1),
                  pixel(xs.upperBound - 1, ys.lowerBound), pixel(xs.upperBound - 1, ys.upperBound - 1)].sorted()[1]
        func ink(_ x: Int, _ y: Int) -> Bool { abs(pixel(x, y) - bg) >= 78 }
        var glyphs: [Glyph] = []
        var x = xs.lowerBound
        while x < xs.upperBound {
            guard ys.contains(where: { ink(x, $0) }) else { x += 1; continue }
            let l = x
            while x < xs.upperBound && ys.contains(where: { ink(x, $0) }) { x += 1 }
            let cols = l..<x
            func occupied(_ y: Int) -> Bool { cols.contains { ink($0, y) } }
            guard let t = ys.first(where: occupied), let b = ys.last(where: occupied) else { return nil }
            let w = x - l, h = b + 1 - t
            if w <= 3 && h == ys.count && (l <= xs.lowerBound + 1 || x >= xs.upperBound - 1) { continue }
            var bits = [UInt16](repeating: 0, count: 12)
            for v in 0..<12 {
                for u in 0..<12 where ink(l + (2 * u + 1) * w / 24, t + (2 * v + 1) * h / 24) {
                    bits[v] |= 1 << u
                }
            }
            let stem = w * 4 <= h && cols.allSatisfy { col in (t...b).allSatisfy { ink(col, $0) } }
            glyphs.append(Glyph(width: w, height: h, bits: bits, stem: stem))
            if glyphs.count > n { return nil }
        }
        return glyphs.count == n ? glyphs : nil
    }

    private mutating func checkIdentifiers(_ cells: [[[Entry]]], grid: Grid) {
        let pairs = Dictionary(uniqueKeysWithValues: zip("I1O0S5B8Z2", "1I0O5S8B2"))
        for c in rows[0].indices {
            let lower = rows.contains { row in row[c].contains(where: \.isLowercase) && row[c].contains(where: \.isNumber) }
            var refs: [Character: [(Int, Glyph)]] = [:]
            var samples: [(Int, [Glyph])] = []
            for r in rows.indices {
                let value = rows[r][c]
                guard cells[r][c].count == 1, TableCell.ambiguous(value), !value.contains(where: \.isLowercase),
                      let shapes = Self.segment(cells[r][c][0], on: grid) else { continue }
                let confidence = cells[r][c][0].confidence
                guard shapes.count == confidence.count else { continue }
                samples.append((r, shapes))
                for (i, ch) in value.enumerated() where pairs[ch] != nil {
                    // Accept a lower-scoring uppercase I only for a solid stem.
                    // Correction still requires a distinct digit from another row.
                    guard confidence[i] >= 85 || (ch == "I" && shapes[i].stem && confidence[i] >= 70 && !lower) else { continue }
                    if ch == "1" && shapes[i].stem { continue }
                    if (refs[ch]?.count ?? 0) < 48 { refs[ch, default: []].append((r, shapes[i])) }
                }
            }
            for (r, shapes) in samples {
                let original = rows[r][c]
                var chars = Array(original)
                var flag = false
                for (i, ch) in original.enumerated() {
                    guard let alt = pairs[ch] else { continue }
                    let g = shapes[i], weak = cells[r][c][0].confidence[i] < 80
                    func matches(_ letter: Character) -> [Glyph] {
                        (refs[letter] ?? []).compactMap { $0.0 != r && $0.1.height == g.height ? $0.1 : nil }
                    }
                    let own = matches(ch), other = matches(alt)
                    let d = own.map(g.distance).min() ?? Int.max
                    let distances = other.map(g.distance)
                    guard g.height >= 9, let best = distances.min(), best <= 8, d >= best + 17, !own.isEmpty else {
                        if weak && d > 6 { flag = true }
                        continue
                    }
                    let stem = ch == "1" && g.stem && !lower && other.contains(where: \.stem) && (weak || own.count >= 2)
                    let supported = distances.filter { $0 <= 8 }.count >= 2
                    let round = "0O".contains(ch) && g.height >= 11 && own.count >= 2 && (weak || supported)
                    if stem || round || (weak && supported && best <= 4 && !"1I".contains(ch)) { chars[i] = alt }
                    flag = true
                }
                if flag {
                    review[TableCell(r, c)] = original
                    rows[r][c] = String(chars)
                }
            }
        }
    }
}
