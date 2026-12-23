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
                guard let folder = Bundle.module.url(forResource: "OCRModels", withExtension: nil) else {
                    throw CocoaError(.fileNoSuchFile)
                }
                let loaded = try LocalOCR(directory: folder)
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

    static func local(_ image: CGImage, job: OCRJob) throws -> Self {
        let size = CGSize(width: image.width, height: image.height)
        let runs = try models.read(image)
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
        for run in runs {
            var text = run.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            var box = run.rect
            if job == .translation {
                guard let begin = text.firstIndex(where: { $0.isLetter || $0.isNumber }),
                      text.contains(where: \.isLetter) else { continue }
                var skipped = 0
                if begin > text.startIndex && text[..<begin].last?.isWhitespace == true {
                    skipped = text[..<begin].utf16.count
                    text = String(text[begin...])
                }
                // OCR occasionally returns the translation symbol or a
                // magnifying glass as text in the same run as the label.
                // Leave that glyph in the screenshot and translate the label.
                let parts = text.split(maxSplits: 1, whereSeparator: \.isWhitespace)
                var icon = false
                if parts.count == 2 {
                    let first = parts[0], next = parts[1].lowercased()
                    icon = ["文A", "A文", "译A", "A译"].contains(String(first)) ||
                        (["Q", "O", "⌕"].contains(String(first)) && ["search", "filter", "find", "搜索"].contains(where: next.hasPrefix))
                    if icon {
                        skipped += text[..<parts[1].startIndex].utf16.count
                        text = String(parts[1])
                    }
                }
                // A menu icon can be inside the detector's line box even when
                // the recognizer emitted no character for it. Keep its pixels.
                if let first = run.glyphs.dropFirst(skipped).compactMap({ $0 }).first,
                   first.minX - box.minX > box.height * (icon ? 0.25 : 0.65) {
                    let start = first.minX - box.height * (icon ? 0.04 : 0.20)
                    box = CGRect(x: start, y: box.minY, width: box.maxX - start, height: box.height)
                }
            }
            box = box.intersection(CGRect(origin: .zero, size: size))
            guard !box.isEmpty else { continue }
            box.origin.y = size.height - box.maxY
            page.lines.append(Line(text: text, rect: box))
        }
        return page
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

    /// Keep both the transport and model working set bounded on long images.
    /// Only overlap the scan, never duplicate a row at a join.
    static func scan(_ image: CGImage, job: OCRJob,
                     tile: (CGImage, OCRJob) throws -> Self) throws -> Self {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let tiles = SensitiveDetector.tiles(width: w, height: h)
        var result = Self()
        var columnCount = 0, compatible = true
        for slice in tiles {
            try autoreleasepool {
                guard let part = tiles.count == 1 ? image : image.cropping(to: slice) else { throw CocoaError(.fileReadUnknown) }
                let page = try tile(part, job)
                if tiles.count == 1 { result = page; return }
                let dx = slice.minX, dy = h - slice.maxY
                let overlap = CGRect(x: dx, y: dy, width: slice.width, height: slice.height)
                let oldLines = result.lines.filter { overlap.intersects($0.rect) }
                for entry in page.lines {
                    let rect = entry.rect.offsetBy(dx: dx, dy: dy)
                    if oldLines.contains(where: { $0.rect.contains(CGPoint(x: rect.midX, y: rect.midY)) }) { continue }
                    result.lines.append(Line(text: entry.text, rect: rect))
                }
                for item in page.masks {
                    let rect = item.rect.offsetBy(dx: dx, dy: dy)
                    if result.masks.contains(where: { $0.kind == item.kind && $0.rect.contains(rect) }) { continue }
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
