import CoreGraphics
import CoreML
import Foundation
import Vision

public enum OCRJob: UInt32, Sendable { case privacy, reading, translation }

public struct RecognizedPage: Codable, Sendable {
    public struct Line: Codable, Sendable {
        public var text: String
        /// Source pixels, lower-left origin for Quartz.
        public var rect: CGRect
        public init(text: String, rect: CGRect) { self.text = text; self.rect = rect }
    }

    public var lines: [Line] = []
    public var codes: [String] = []
    public var rows: [[String]] = []
    var rowFrames: [CGRect] = []
    public var review: [TableCell: String] = [:]
    public var masks: [PrivacySuggestion] = []

    /// Only the worker and the test runner need to hold a model. A direct
    /// fallback is available for a developer build missing the helper.
    private final class Models: @unchecked Sendable {
        private let lock = NSLock()
        private var engine: LocalOCR?

        func read(_ image: CGImage) throws -> [OCRRun] {
            try lock.withLock {
                if let engine { return try engine.recognize(image) }
                let loaded = try LocalOCR()
                engine = loaded
                return try loaded.recognize(image)
            }
        }

        func release() { lock.withLock { engine = nil } }
    }

    private static let models = Models()
    static func release() { models.release() }

    /// Vision is used only for barcodes. No Vision text or document request
    /// runs, including at startup, when a scan is cancelled, or on fallback.
    private static func barcodes(in image: CGImage) throws -> [VNBarcodeObservation] {
        let request = VNDetectBarcodesRequest()
        if let stages = try? request.supportedComputeStageDevices {
            for (stage, devices) in stages {
                for case .cpu(let cpu) in devices { request.setComputeDevice(.cpu(cpu), for: stage) }
            }
        }
        try VNImageRequestHandler(cgImage: image).perform([request])
        return request.results ?? []
    }

    static func recognize(_ image: CGImage) throws -> [OCRRun] {
        try models.read(image)
    }

    static func local(_ image: CGImage, job: OCRJob) throws -> Self {
        try assemble(image, job: job, runs: recognize(image))
    }

    static func assemble(_ image: CGImage, job: OCRJob, runs: [OCRRun]) throws -> Self {
        let size = CGSize(width: image.width, height: image.height)
        let bars = job == .translation ? [] : try barcodes(in: image)
        var page = Self()
        if job == .privacy {
            let lines = runs.map { RecognizedTextLine(text: $0.text, glyphs: $0.glyphs) }
            let findings = bars.map { bar in
                let b = VNImageRectForNormalizedRect(bar.boundingBox, image.width, image.height)
                let box = CGRect(x: b.minX, y: size.height - b.maxY, width: b.width, height: b.height)
                return SensitiveFinding(kind: .code, text: bar.symbology == .qr ? "二维码" : "条形码", rect: box)
            }
            page.masks = SensitiveDetector.suggestions(in: lines, codes: findings, size: size)
            return page
        }
        if job == .reading {
            let table = OCRTable(image: image, lines: runs)
            page.rows = table.rows
            page.rowFrames = table.rowFrames
            page.review = table.review
            page.codes = bars.compactMap(\.payloadStringValue)
        }
        func append(_ text: String, in rect: CGRect) {
            var box = rect.intersection(CGRect(origin: .zero, size: size))
            guard !text.isEmpty, !box.isEmpty else { return }
            box.origin.y = size.height - box.maxY
            page.lines.append(Line(text: text, rect: box))
        }
        for run in runs {
            if job == .translation {
                for label in Self.translationLabels(run) { append(label.text, in: label.rect) }
            } else {
                append(run.text.trimmingCharacters(in: .whitespacesAndNewlines), in: run.rect)
            }
        }
        return page
    }

    /// A single OCR run may span adjacent buttons. Keep glyph offsets in the
    /// original UTF-16 string, including leading whitespace and wide characters.
    static func translationLabels(_ run: OCRRun) -> [Line] {
        let words = run.text.split(whereSeparator: \.isWhitespace)
        guard let first = words.first, let last = words.last else { return [] }
        let box = run.rect, h = box.height
        let horizontal = abs(run.frame.angle) < 0.18 && run.glyphs.count == run.text.utf16.count
        func glyph(_ i: Int) -> CGRect? {
            horizontal && run.glyphs.indices.contains(i) ? run.glyphs[i] : nil
        }
        var ranges: [Range<String.Index>] = []
        var start = first.startIndex
        if horizontal, run.text.contains("  ") {
            for (a, b) in zip(words, words.dropFirst()) where run.text[a.endIndex..<b.startIndex].count > 1 {
                if let left = glyph(a.endIndex.utf16Offset(in: run.text) - 1),
                   let right = glyph(b.startIndex.utf16Offset(in: run.text)),
                   right.minX - left.maxX > 0.8 * h {
                    ranges.append(start..<a.endIndex)
                    start = b.startIndex
                }
            }
        }
        ranges.append(start..<last.endIndex)
        return ranges.compactMap { range in
            var label = run.text[range]
            guard label.contains(where: \.isLetter) else { return nil }
            let parts = label.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            if parts.count == 2 {
                let token = parts[0], next = parts[1].lowercased()
                let icon = token.allSatisfy { !$0.isLetter && !$0.isWholeNumber }
                    || ["文A", "A文", "译A", "A译"].contains(String(token))
                    || (token.count == 1 && "①②③④⑤⑥⑦⑧⑨⑩".contains(token))
                    || (["Q", "O", "⌕"].contains(String(token)) && ["search", "filter", "find", "搜索"].contains(where: next.hasPrefix))
                if icon { label = parts[1] }
            }
            let dropdown = label.count <= 28 && label.last.map { "✓√⌄▾▼⌃▴".contains($0) } == true
            if dropdown {
                label = label.dropLast()
                while label.last?.isWhitespace == true { label = label.dropLast() }
            }
            guard label.contains(where: \.isLetter) else { return nil }
            var x0 = box.minX, x1 = box.maxX
            if let left = glyph(label.startIndex.utf16Offset(in: run.text)),
               label.startIndex != first.startIndex || left.minX - x0 > h * 0.65 {
                x0 = max(x0, left.minX - h * 0.08)
            }
            if let right = glyph(label.endIndex.utf16Offset(in: run.text) - 1),
               label.endIndex != last.endIndex || label.startIndex != first.startIndex
                    || (label.count <= 28 && x1 - right.maxX > h * 0.6) {
                // A recognised chevron shares its estimated boundary with
                // the last letter. Keep the cut in the gap before the icon.
                x1 = min(x1, right.maxX + h * (dropdown ? -0.12 : 0.06))
            }
            guard x1 > x0 else { return nil }
            return Line(text: String(label), rect: CGRect(x: x0, y: box.minY, width: x1 - x0, height: h))
        }
    }

    /// Row text alone is ambiguous (e.g. identical line items in a receipt).
    /// Match only physical overlap. Prefer rows away from a clipped tile edge.
    mutating func appendRows(_ page: Self, in tile: CGRect) {
        let existing = rowFrames.indices.reversed().prefix { rowFrames[$0].maxY > tile.minY }
        var destinations = [Int: Int]()
        for (i, local) in page.rowFrames.enumerated() {
            let frame = local.offsetBy(dx: 0, dy: tile.minY)
            let duplicate = existing.first { old in
                let previous = rowFrames[old]
                let common = min(previous.maxY, frame.maxY) - max(previous.minY, frame.minY)
                return common >= 0.55 * min(previous.height, frame.height)
            }
            if let old = duplicate {
                guard local.minY > 2,
                      frame.height > rowFrames[old].height * 1.18
                        || page.rows[i].filter({ !$0.isEmpty }).count > rows[old].filter({ !$0.isEmpty }).count
                else { continue }
                destinations[i] = old
                review = review.filter { $0.key.row != old }
                rowFrames[old] = frame
                rows[old] = page.rows[i]
            } else {
                destinations[i] = rows.count
                rowFrames.append(frame)
                rows.append(page.rows[i])
            }
        }
        for (cell, value) in page.review {
            if let r = destinations[cell.row] { review[TableCell(r, cell.column)] = value }
        }
    }

    /// A clipped row can be shorter than half of the full row, so indexing
    /// just the centre would miss it. Include every band its pixels touch.
    private struct TileIndex {
        private var bands = [Int: [Int]]()

        private func range(_ r: CGRect) -> ClosedRange<Int> {
            (Int(r.minY) >> 5)...(Int(r.maxY) >> 5)
        }

        mutating func add(_ i: Int, _ r: CGRect) {
            for band in range(r) { bands[band, default: []].append(i) }
        }

        func first(in r: CGRect, where match: (Int) -> Bool) -> Int? {
            for band in range(r) {
                if let i = bands[band]?.first(where: match) { return i }
            }
            return nil
        }
    }

    /// Keep both the transport and model working set bounded on long images.
    /// Only overlap the scan, never duplicate a row at a join.
    static func scan(_ image: CGImage, job: OCRJob,
                     tile: (CGImage, OCRJob) throws -> Self) throws -> Self {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let tiles = SensitiveDetector.tiles(width: w, height: h)
        var result = Self()
        var textIndex = TileIndex(), maskIndex = TileIndex()
        var readings: [(tile: Int, margin: CGFloat)] = []
        var columnCount = 0, compatible = true
        for (number, slice) in tiles.enumerated() {
            try autoreleasepool {
                guard let part = tiles.count == 1 ? image : image.cropping(to: slice) else { throw CocoaError(.fileReadUnknown) }
                let page = try tile(part, job)
                // Reject corrupt helper output before indexing coordinates or
                // presenting an incomplete set of privacy suggestions.
                func valid(_ r: CGRect) -> Bool {
                    r.size.width > 0 && r.size.height > 0 && r.origin.x >= -1 && r.origin.y >= -1
                        && r.origin.x + r.size.width <= slice.width + 1 && r.origin.y + r.size.height <= slice.height + 1
                }
                guard page.lines.allSatisfy({ valid($0.rect) }), page.masks.allSatisfy({ valid($0.rect) }) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                if tiles.count == 1 { result = page; return }
                let dx = slice.minX, dy = h - slice.maxY
                for entry in page.lines {
                    let rect = entry.rect.offsetBy(dx: dx, dy: dy)
                    // Only artificial edges can truncate a line. Keep a lone
                    // reading even at an edge, and never merge within a tile.
                    var margin = max(4, rect.height * 0.5)
                    if dx > 0 { margin = min(margin, entry.rect.minX) }
                    if dy > 0 { margin = min(margin, entry.rect.minY) }
                    if slice.maxX < w { margin = min(margin, slice.width - entry.rect.maxX) }
                    if slice.minY > 0 { margin = min(margin, slice.height - entry.rect.maxY) }
                    let line = Line(text: entry.text, rect: rect)
                    if let i = textIndex.first(in: rect, where: { i in
                        guard readings[i].tile != number else { return false }
                        let old = result.lines[i].rect
                        let shared = old.intersection(rect)
                        return shared.width > 0.68 * min(old.width, rect.width)
                            && shared.height > 0.68 * min(old.height, rect.height)
                    }) {
                        guard margin > readings[i].margin else { continue }
                        result.lines[i] = line
                        readings[i] = (number, margin)
                        textIndex.add(i, rect)
                    } else {
                        textIndex.add(result.lines.count, rect)
                        readings.append((number, margin))
                        result.lines.append(line)
                    }
                }
                for item in page.masks {
                    let rect = item.rect.offsetBy(dx: dx, dy: dy)
                    if maskIndex.first(in: rect, where: {
                        result.masks[$0].kind == item.kind && result.masks[$0].rect.contains(rect)
                    }) != nil { continue }
                    maskIndex.add(result.masks.count, rect)
                    result.masks.append(PrivacySuggestion(id: result.masks.count, kind: item.kind, text: item.text, rect: rect))
                }
                for code in page.codes where !result.codes.contains(code) { result.codes.append(code) }
                if job == .reading && !page.lines.isEmpty {
                    let n = page.rows.first?.count ?? 0
                    if columnCount == 0 { columnCount = n }
                    compatible = compatible && n > 1 && n == columnCount && slice.width == w
                        && page.rowFrames.count == page.rows.count
                    if compatible { result.appendRows(page, in: slice) }
                }
            }
        }
        if !compatible { result.rows = []; result.rowFrames = []; result.review = [:] }
        // Reading order should not depend on sub-pixel top-edge differences.
        var ordered: [Line] = [], band: [Line] = []
        for line in result.lines.sorted(by: { $0.rect.midY > $1.rect.midY }) {
            if let first = band.first, first.rect.midY - line.rect.midY > first.rect.height * 0.52 {
                ordered += band.sorted { $0.rect.minX < $1.rect.minX }
                band.removeAll(keepingCapacity: true)
            }
            band.append(line)
        }
        result.lines = ordered + band.sorted { $0.rect.minX < $1.rect.minX }
        return result
    }
}
