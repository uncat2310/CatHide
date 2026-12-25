import CoreGraphics

/// On tall OCR pages only examine nearby rows. The caller sets a band at
/// least as tall as the largest allowed gap, then checks the exact geometry.
/// Keep original indices to break ties even across band boundaries.
struct RowBands {
    private let span: CGFloat
    private var bands: [CGFloat: [Int]] = [:]

    init<T>(_ lines: [T], heights: CGFloat, rect: (T) -> CGRect) {
        span = max(2, heights * lines.reduce(0) { max($0, rect($1).height) })
    }

    private func band(_ y: CGFloat) -> CGFloat { (y / span).rounded(.down) }

    mutating func add(_ i: Int, _ r: CGRect, replacing old: CGRect? = nil) {
        let key = band(r.midY)
        if let old, band(old.midY) == key { return }
        bands[key, default: []].append(i)
    }

    func contains(near y: CGFloat, where test: (Int) -> Bool) -> Bool {
        let key = band(y)
        for b in [key, key - 1, key + 1] {
            if let indices = bands[b], indices.contains(where: test) { return true }
        }
        return false
    }

    func best(near y: CGFloat, score: (Int) -> CGFloat?) -> Int? {
        var best: Int?
        var distance = CGFloat.infinity
        let key = band(y)
        for b in [key, key - 1, key + 1] {
            guard let indices = bands[b] else { continue }
            for i in indices {
                if let d = score(i), d < distance || (d == distance && i < (best ?? Int.max)) {
                    best = i
                    distance = d
                }
            }
        }
        return best
    }

    func last(near r: CGRect, matching test: (Int) -> Bool) -> Int? {
        best(near: r.midY) { test($0) ? -CGFloat($0) : nil }
    }
}
