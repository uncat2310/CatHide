import CoreGraphics
import Foundation

/// Pixel coordinates, origin at the top left. The axes can be slightly
/// non-orthogonal after rounding the detector input to multiples of 32.
struct OCRBox {
    var origin: CGPoint
    var right: CGPoint
    var down: CGPoint

    init(origin: CGPoint, right: CGPoint, down: CGPoint) {
        self.origin = origin
        self.right = right
        self.down = down
    }

    init(_ rect: CGRect) {
        self.init(origin: rect.origin, right: CGPoint(x: rect.width, y: 0), down: CGPoint(x: 0, y: rect.height))
    }

    var width: CGFloat { hypot(right.x, right.y) }
    var height: CGFloat { hypot(down.x, down.y) }
    var angle: CGFloat { atan2(right.y, right.x) }
    var bounds: CGRect { span(0, 1) }

    func span(_ from: CGFloat, _ to: CGFloat) -> CGRect {
        let l = origin.x + from * right.x, t = origin.y + from * right.y
        let w = (to - from) * right.x, h = (to - from) * right.y
        return CGRect(x: l + min(0, w) + min(0, down.x), y: t + min(0, h) + min(0, down.y),
                      width: abs(w) + abs(down.x), height: abs(h) + abs(down.y))
    }

    var readingDirection: Self {
        guard height > width * 1.5 else { return self }
        return Self(origin: CGPoint(x: origin.x + right.x, y: origin.y + right.y),
                    right: down, down: CGPoint(x: -right.x, y: -right.y))
    }

    func padded(_ amount: CGFloat) -> Self {
        let dx = amount / width, dy = amount / height
        return Self(origin: CGPoint(x: origin.x - right.x * dx - down.x * dy,
                                    y: origin.y - right.y * dx - down.y * dy),
                    right: CGPoint(x: right.x * (1 + 2 * dx), y: right.y * (1 + 2 * dx)),
                    down: CGPoint(x: down.x * (1 + 2 * dy), y: down.y * (1 + 2 * dy)))
    }

    func scaled(x: CGFloat, y: CGFloat) -> Self {
        func scale(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x * x, y: p.y * y) }
        return Self(origin: scale(origin), right: scale(right), down: scale(down))
    }

    /// Find the smallest rectangle aligned with a convex hull edge. Row
    /// extrema arrive in y order, so building both hull chains is linear.
    private static func enclosing(_ points: [CGPoint]) -> Self? {
        guard points.count >= 4 else { return nil }
        var hull: [CGPoint] = []
        func append(_ p: CGPoint, start: Int) {
            while hull.count >= start + 2 {
                let a = hull[hull.count - 2], b = hull[hull.count - 1]
                if (b.x - a.x) * (p.y - a.y) > (b.y - a.y) * (p.x - a.x) { break }
                hull.removeLast()
            }
            hull.append(p)
        }
        for p in points { append(p, start: 0) }
        hull.removeLast()
        let start = hull.count
        for p in points.reversed() { append(p, start: start) }
        hull.removeLast()
        var best: Self?
        var minArea = CGFloat.infinity
        for i in hull.indices {
            let p = hull[i], q = hull[(i + 1) % hull.count]
            var x = q.x - p.x, y = q.y - p.y
            let length = hypot(x, y)
            guard length > 0 else { continue }
            if abs(y) > abs(x) { (x, y) = (y, -x) }
            let scale = (x < 0 ? -1 : 1) / length
            x *= scale
            y *= scale
            var l = CGFloat.infinity, r = -l, t = l, b = -l
            for v in hull {
                let u = v.x * x + v.y * y, w = v.y * x - v.x * y
                l = min(l, u)
                r = max(r, u)
                t = min(t, w)
                b = max(b, w)
            }
            let area = (r - l) * (b - t)
            guard area < minArea else { continue }
            minArea = area
            best = Self(origin: CGPoint(x: l * x - t * y, y: l * y + t * x),
                        right: CGPoint(x: x * (r - l), y: y * (r - l)),
                        down: CGPoint(x: -y * (b - t), y: x * (b - t)))
        }
        return best
    }

    /// Expand the detector's shrunk text contours, mirroring CatHide Windows.
    /// A one-pixel sentinel around the map keeps the flood fill bounds-safe.
    static func detect(_ scores: UnsafeBufferPointer<Float>, width w: Int, height h: Int,
                       original: CGSize) -> [Self] {
        guard w > 1, h > 1, scores.count == w * h else { return [] }
        let stride = w + 2
        var mask = [UInt8](repeating: 0, count: stride * (h + 2))
        for y in 0..<h {
            let row = (y + 1) * stride + 1
            for x in 0..<w where scores[y * w + x] > 0.30 {
                let i = row + x
                mask[i] = 1
                if x + 1 < w { mask[i + 1] = 1 }
                if y + 1 < h {
                    mask[i + stride] = 1
                    if x + 1 < w { mask[i + stride + 1] = 1 }
                }
            }
        }
        let neighbours = [-stride-1, -stride, -stride+1, -1, 1, stride-1, stride, stride+1]
        var l = [Int](repeating: w, count: h), r = [Int](repeating: -1, count: h)
        var stack: [Int] = [], points: [CGPoint] = [], regions: [Self] = []
        for seed in mask.indices where mask[seed] != 0 {
            stack.append(seed)
            mask[seed] = 0
            var top = h, bottom = 0
            while let i = stack.popLast() {
                let y = i / stride - 1, x = i % stride - 1
                top = min(top, y)
                bottom = max(bottom, y)
                l[y] = min(l[y], x)
                r[y] = max(r[y], x)
                for offset in neighbours where mask[i + offset] != 0 {
                    mask[i + offset] = 0
                    stack.append(i + offset)
                }
            }
            points.removeAll(keepingCapacity: true)
            var sum: Float = 0
            var count = 0
            for y in top...bottom {
                let left = l[y], right = r[y] + 1
                l[y] = w
                r[y] = -1
                guard left < right else { continue }
                for x in left..<right { sum += scores[y * w + x] }
                count += right - left
                points.append(CGPoint(x: left, y: y))
                points.append(CGPoint(x: right, y: y))
            }
            guard count >= 9, sum >= Float(count) * 0.45, let end = points.last else { continue }
            points.append(CGPoint(x: points[points.count - 2].x, y: end.y + 1))
            points.append(CGPoint(x: end.x, y: end.y + 1))
            guard let box = enclosing(points), min(box.width, box.height) >= 2.9 else { continue }
            let pad = 0.8 * box.width * box.height / (box.width + box.height)
            regions.append(box.padded(pad).scaled(x: original.width / CGFloat(w), y: original.height / CGFloat(h)))
            if regions.count == 1000 { break }
        }
        return regions
    }
}
