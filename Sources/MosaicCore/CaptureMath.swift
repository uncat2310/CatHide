import CoreGraphics
import Foundation

public struct VideoProfile: Sendable {
    public let width, height, fps, bitrate: Int
    public init(width: Int, height: Int, resolution: Int, rate: Int, refresh: Int, hevc: Bool) {
        let short = [720, 1080, 1440].contains(resolution) ? resolution : 1080
        let scale = min(
            1, Double(short) / Double(max(1, min(width, height))),
            Double(short * 16 / 9) / Double(max(1, max(width, height))))
        func even(_ n: Int) -> Int {
            max(2, min(n / 2, Int((Double(n) * scale / 2).rounded())) * 2)
        }
        self.width = even(width)
        self.height = even(height)
        fps = min([30, 60, 120].contains(rate) ? rate : 30, refresh > 0 ? refresh : 60)
        let pixels = Double(self.width * self.height)
        let base = 2_400_000 * pow(pixels / (1920 * 1080), 1.05)
        bitrate = max(300000, Int(base * pow(Double(fps) / 30, 0.78) * (hevc ? 0.68 : 1)))
    }
}

// Each row is represented by a strip of luminance samples. Ignore fixed headers,
// footers and edges. Reject repetitive matches rather than silently skipping rows.
public enum ScrollMatch: Equatable, Sendable {
    case stationary, uncertain
    case shift(Int)
    public static func signature(_ image: CGImage) -> [UInt8] {
        let w = 48
        let h = image.height
        var rows = [UInt8](repeating: 0, count: w * h)
        rows.withUnsafeMutableBytes { bytes in
            guard
                let ctx = CGContext(
                    data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)
            else { return }
            ctx.interpolationQuality = .low
            ctx.draw(image, in: CGRect(x: -2, y: 0, width: w + 4, height: h))
        }
        return rows
    }

    /// Detect a stationary neighbouring pane. Sample vertically, preserving the
    /// horizontal pixel coordinates so the preview can trim exactly at the split.
    public static func scrollingColumns(_ first: CGImage, _ next: CGImage) -> Range<Int>? {
        let w = first.width
        guard next.width == w, first.height == next.height, w >= 80 else { return nil }
        let lines = 96
        func samples(_ frame: CGImage) -> [UInt8] {
            var values = [UInt8](repeating: 0, count: w * lines)
            values.withUnsafeMutableBytes { data in
                guard
                    let ctx = CGContext(
                        data: data.baseAddress, width: w, height: lines, bitsPerComponent: 8, bytesPerRow: w,
                        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)
                else { return }
                ctx.interpolationQuality = .none
                ctx.draw(frame, in: CGRect(x: 0, y: 0, width: w, height: lines))
            }
            return values
        }
        let a = samples(first)
        let b = samples(next)
        var moving = [Bool](repeating: false, count: w)
        var textured = moving
        for x in 0..<w {
            var changes = 0
            var edges = 0
            for y in 10..<86 {
                let i = y * w + x
                if abs(Int(a[i]) - Int(b[i])) > 3 { changes += 1 }
                if abs(Int(a[i]) - Int(a[i - w])) > 4 { edges += 1 }
            }
            moving[x] = changes >= 4
            textured[x] = edges >= 3
        }
        guard let center = (0..<w).filter({ moving[$0] }).min(by: { abs($0 - w / 2) < abs($1 - w / 2) }),
            abs(center - w / 2) < w / 4
        else { return nil }
        // Ignore isolated edge motion such as the scroll thumb, while preserving
        // white margins that have no evidence of a second pane.
        var lo = center
        var hi = center
        for x in 0..<w where moving[x] {
            if x < w / 30 || x >= w - w / 30 { continue }
            lo = min(lo, x)
            hi = max(hi, x)
        }
        if lo <= w / 30 { lo = 0 }
        if hi >= w - 1 - w / 30 { hi = w - 1 }
        guard hi - lo > w / 3 else { return nil }
        let right = hi + 1
        let leftSplit = lo > w / 14 && textured[..<lo].filter { $0 }.count > lo / 10
        let rightSplit = w - right > w / 14 && textured[right...].filter { $0 }.count > (w - right) / 10
        // A conventional scrollbar moves too, but only its narrow thumb
        // changes. Require the same two tones in both frames and a thumb
        // of roughly constant length that has moved down the track.
        func isTrack(_ x: Int) -> Bool {
            // Rounded ends introduce antialiasing. Estimate the colors from
            // all changes instead of using the very first changed pixel.
            var low = 255, high = 0
            for y in 0..<lines {
                let i = y * w + x
                let u = Int(a[i]), v = Int(b[i])
                if abs(u - v) < 24 { continue }
                low = min(low, u, v)
                high = max(high, u, v)
            }
            guard high > low else { return false }
            var lighter = 0, darker = 0, other = 0
            for y in 0..<lines {
                let i = y * w + x
                let u = Int(a[i]), v = Int(b[i])
                if abs(u - low) <= 4 && abs(v - high) <= 4 {
                    lighter += 1
                } else if abs(u - high) <= 4 && abs(v - low) <= 4 {
                    darker += 1
                } else if min(abs(u - low), abs(u - high)) > 4 || min(abs(v - low), abs(v - high)) > 4 {
                    other += 1
                }
            }
            return lighter >= 2 && darker >= 2 && abs(lighter - darker) <= 3 && other <= 6
        }
        let edge = rightSplit ? right : w
        let limit = min(48, (edge - lo) / 10)
        var width = 0
        while width <= limit && isTrack(edge - width - 1) { width += 1 }
        let trimBar = width >= 6 && width <= limit
        guard leftSplit || rightSplit || trimBar else { return nil }
        return (leftSplit ? lo : 0)..<(edge - (trimBar ? width : 0))
    }

    public static func compare(_ a: [UInt8], _ b: [UInt8], columns: Int) -> Self {
        alignment(a, b, columns: columns).motion
    }

    /// Join midway through the confirmed overlap, keeping a fixed header from
    /// the first view and a fixed footer from the last one, exactly once.
    public static func alignment(_ a: [UInt8], _ b: [UInt8], columns: Int) -> (motion: Self, seam: Int) {
        var band = 0..<0
        let motion = match(a, b, columns: columns, band: &band)
        guard case .shift(let d) = motion else { return (motion, 0) }
        return (motion, (band.lowerBound + d + band.upperBound) / 2)
    }

    private static func match(_ a: [UInt8], _ b: [UInt8], columns: Int, band: inout Range<Int>) -> Self {
        guard columns > 0, a.count == b.count, a.count % columns == 0 else { return .uncertain }
        let h = a.count / columns
        guard h >= 60 else { return .uncertain }
        if a == b { return .stationary }
        // Match only changing columns. A stationary neighbouring list otherwise
        // pulls the best match towards zero or a multiple of its row height.
        let active = (0..<columns).filter { x in
            var change = 0
            for y in stride(from: h / 9, to: h - h / 9, by: max(1, h / 100)) {
                let i = y * columns + x
                change += abs(Int(a[i]) - Int(b[i]))
            }
            return change > 10
        }
        guard !active.isEmpty else { return .stationary }
        if columns >= 16 && !active.contains(where: { abs($0 - columns / 2) <= columns / 4 }) { return .uncertain }
        // A browser toolbar, bookmarks and sticky navigation can occupy much
        // more than 1/9 of a short selection. Find the first band with actual
        // motion, ignoring single-row noise and a blinking caret.
        func moving(_ y: Int) -> Bool {
            var count = 0
            for x in active {
                let i = y * columns + x
                if abs(Int(a[i]) - Int(b[i])) > 2 { count += 1 }
            }
            return count >= min(active.count, max(2, active.count / 12))
        }
        let limit = h * 2 / 5
        var top = h / 9
        for y in stride(from: top, to: limit, by: 8) {
            let band = (y..<(y + 8)).filter(moving)
            if band.count >= 2 { top = band[0]; break }
            top = y + 8
        }
        let normalBottom = h - h / 9
        var bottom = normalBottom
        for y in stride(from: normalBottom - 1, through: h - limit, by: -8) {
            let changed = (y-7...y).filter(moving)
            if changed.count >= 2, let last = changed.last { bottom = last + 1; break }
            bottom = y - 7
        }
        func find(start top: Int, end bottom: Int, lanes active: [Int]) -> Self {
            guard bottom - top >= 20 else { return .uncertain }
            func score(_ d: Int, _ step: Int, below cutoff: Double = .infinity) -> Double {
                var total = 0
                let count = ((bottom - d - top + step - 1) / step) * active.count
                let bound = cutoff * Double(count)
                for y in stride(from: top, to: bottom - d, by: step) {
                    for x in active {
                        let i = y * columns + x
                        total += abs(Int(a[i + d * columns]) - Int(b[i]))
                    }
                    // Remaining absolute differences are nonnegative, so this
                    // candidate cannot enter the shortlist, even with a perfect tail.
                    if Double(total) > bound { return .infinity }
                }
                return Double(total) / Double(count)
            }
            let coarse = max(1, (bottom - top) / 220)
            let baseline = score(0, 1)
            if baseline < 0.12 { return .stationary }
            let maximum = min(h * 3 / 5, bottom - top - max(16, (bottom - top) / 4))
            guard maximum > 0 else { return .uncertain }
            var picks: [(Int, Double)] = []
            picks.reserveCapacity(13)
            for d in 1...maximum {
                let limit = picks.count == 12 ? picks[11].1 : Double.infinity
                let cost = score(d, coarse, below: limit)
                guard cost < limit else { continue }
                let index = picks.firstIndex { $0.1 > cost } ?? picks.count
                picks.insert((d, cost), at: index)
                if picks.count > 12 { picks.removeLast() }
            }
            let best = coarse == 1 ? picks : picks.map { ($0.0, score($0.0, 1)) }.sorted { $0.1 < $1.1 }
            guard let first = best.first, first.1 < 4, first.1 < baseline * 0.55 else { return .uncertain }
            if best.dropFirst().contains(where: { abs($0.0 - first.0) > 2 && $0.1 < first.1 * 1.2 + 0.08 }) {
                return .uncertain
            }
            band = top..<bottom
            return .shift(first.0)
        }

        let primary = find(start: top, end: bottom, lanes: active)
        if case .shift = primary { return primary }
        // An empty patch of a document can look like a fixed footer.
        if bottom < normalBottom {
            let full = find(start: top, end: normalBottom, lanes: active)
            if full != .uncertain { return full }
        }
        guard primary == .uncertain, columns >= 24 else { return primary }
        // A sticky README heading can appear mid-scroll while the sidebar
        // changes independently. Retry in the lower, central content, with
        // the same uniqueness test. Never guess based on wheel distance.
        let central = active.filter { $0 >= columns / 5 && $0 < columns * 3 / 4 }
        guard central.count >= 5 else { return .uncertain }
        let retry = find(start: min(limit, max(top + h / 10, h * 3 / 10)), end: bottom, lanes: central)
        return retry == .stationary ? .uncertain : retry
    }
}

public struct Trim: Equatable, Sendable {
    public var left = 0, top = 0
    public var right: Int, bottom: Int
    public var cuts: [Range<Int>] = []
    public init(width: Int, height: Int) {
        right = width
        bottom = height
    }
    public var bands: [Range<Int>] {
        var cursor = top
        var result: [Range<Int>] = []
        for cut in cuts.sorted(by: { $0.lowerBound < $1.lowerBound })
        where cut.upperBound > cursor && cut.lowerBound < bottom {
            if cursor < cut.lowerBound { result.append(cursor..<cut.lowerBound) }
            cursor = max(cursor, cut.upperBound)
        }
        if bottom > cursor { result.append(cursor..<bottom) }
        return result
    }
    public var height: Int { bands.reduce(0) { $0 + $1.count } }
    /// Adjacent or overlapping cuts form one visible seam. Only restore that gap.
    public func restoringSeam(after end: Int) -> Trim? {
        let visible = bands
        guard let i = visible.firstIndex(where: { $0.upperBound == end }),
              i + 1 < visible.count else { return nil }
        let gap = end..<visible[i + 1].lowerBound
        var result = self
        result.cuts.removeAll { $0.overlaps(gap) }
        return result
    }

    public func sourceY(_ y: Int) -> Int {
        var offset = y
        for band in bands {
            if offset < band.count { return band.lowerBound + offset }
            offset -= band.count
        }
        return bottom
    }
}

extension Trim {
    public enum Edge: CaseIterable, Sendable { case left, right, top, bottom }

    /// All drag distances refer to the visible, stitched image, in original pixels.
    public func trimming(_ edge: Edge, by pixels: Int, width: Int, height originalHeight: Int) -> Trim {
        var next = self
        let minWidth = min(24, right - left)
        let minHeight = min(24, height)
        switch edge {
        case .left: next.left = max(0, min(right - minWidth, left + pixels))
        case .right: next.right = min(width, max(left + minWidth, right + pixels))
        case .top, .bottom:
            // Map both directions through previous cuts, including reopening an end trim.
            var page = self
            page.top = 0
            page.bottom = originalHeight
            let before = page.bands.reduce(0) { $0 + max(0, min(top, $1.upperBound) - $1.lowerBound) }
            if edge == .top {
                let row = max(0, min(before + height - minHeight, before + pixels))
                next.top = row == 0 ? 0 : page.sourceY(row)
            } else {
                let row = min(page.height, max(before + minHeight, before + height + pixels))
                next.bottom = row == page.height ? originalHeight : page.sourceY(row - 1) + 1
            }
        }
        return next
    }

    public func removingRows(_ rows: Range<Int>) -> Trim {
        let lo = max(0, rows.lowerBound), hi = min(height, rows.upperBound)
        guard hi > lo, hi - lo < height else { return self }
        var next = self
        next.cuts.append(sourceY(lo)..<(sourceY(hi - 1) + 1))
        return next
    }
}
