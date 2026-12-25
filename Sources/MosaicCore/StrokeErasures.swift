import CoreGraphics

extension MosaicStroke {
    /// Original-pixel bounds shared by tile lookup and the eraser. A quadratic
    /// stays in the hull of its control points. The arrowhead extends at most
    /// half its length beyond that hull. Leave two pixels for antialiasing.
    var paintBounds: CGRect {
        if let rect { return rect.standardized.insetBy(dx: -1, dy: -1) }
        guard let first = points.first else { return .null }
        var left = first.x, right = first.x, low = first.y, high = first.y
        for p in points.dropFirst() {
            left = min(left, p.x); right = max(right, p.x)
            low = min(low, p.y); high = max(high, p.y)
        }
        let pad = (tool == .arrow ? max(6, diameter * 2.5) : diameter / 2) + 2
        return CGRect(x: left - pad, y: low - pad, width: right - left + 2 * pad, height: high - low + 2 * pad)
    }
}

/// Preserve the original strokes for undo. Only a mark touched by a later
/// eraser needs a replacement outline. No full-page alpha layer on long images.
public struct StrokeErasures {
    private var visible: [Int: CGPath] = [:]
    public subscript(index: Int) -> CGPath? { visible[index] }
    public var isEmpty: Bool { visible.isEmpty }

    public init(_ marks: [MosaicStroke] = [], includeMosaic: Bool = false) {
        guard marks.contains(where: { $0.tool == .eraser }) else { return }
        rebuild(marks, bounds: marks.map(\.paintBounds), includeMosaic: includeMosaic)
    }

    init(_ marks: [MosaicStroke], bounds: [CGRect]) {
        rebuild(marks, bounds: bounds, includeMosaic: false)
    }

    private mutating func rebuild(_ marks: [MosaicStroke], bounds: [CGRect], includeMosaic: Bool) {
        for i in marks.indices where marks[i].tool == .eraser {
            _ = cut(marks[i], area: bounds[i], marks: marks[..<i], bounds: bounds, includeMosaic: includeMosaic)
        }
    }

    /// The editor composites masking in tiles. The capture overlay can cut
    /// its own vector mask here as well, without modifying the frozen image.
    @discardableResult
    public mutating func apply(_ eraser: MosaicStroke, to marks: ArraySlice<MosaicStroke>,
                               includeMosaic: Bool = false) -> Bool {
        guard eraser.tool == .eraser else { return false }
        return cut(eraser, area: eraser.paintBounds, marks: marks, bounds: nil, includeMosaic: includeMosaic)
    }

    private mutating func cut(_ eraser: MosaicStroke, area: CGRect, marks: ArraySlice<MosaicStroke>,
                              bounds: [CGRect]?, includeMosaic: Bool) -> Bool {
        guard !area.isNull else { return false }
        var outline: CGPath?
        var changed = false
        for i in marks.indices {
            let box = bounds?[i] ?? marks[i].paintBounds
            guard box.intersects(area), marks[i].isAnnotation || (includeMosaic && marks[i].tool != .eraser) else { continue }
            // Most erasers only touch a mask. Build a path once, only if a
            // previous mark might actually need a vector subtraction.
            let wipe = outline ?? Self.outline(eraser)
            outline = wipe
            let shape = visible[i] ?? Self.outline(marks[i])
            guard !shape.isEmpty, shape.intersects(wipe) else { continue }
            visible[i] = shape.subtracting(wipe)
            changed = true
        }
        return changed
    }

    public static func outline(_ mark: MosaicStroke) -> CGPath {
        if let rect = mark.rect { return CGPath(rect: rect, transform: nil) }
        guard let first = mark.points.first else { return CGMutablePath() }
        let d = mark.diameter
        if mark.tool == .arrow, let last = mark.points.last, last != first {
            let p = MosaicRenderer.arrowPaths(from: first, to: last, width: d,
                control: mark.points.count == 3 ? mark.points[1] : nil)
            let shaft = p.shaft.copy(strokingWithWidth: p.width, lineCap: .round, lineJoin: .round, miterLimit: 1)
            return shaft.union(p.head)
        }
        if mark.points.count == 1 {
            return CGPath(ellipseIn: CGRect(x: first.x - d / 2, y: first.y - d / 2, width: d, height: d),
                          transform: nil)
        }
        let line = CGMutablePath()
        line.addLines(between: mark.points)
        return line.copy(strokingWithWidth: d, lineCap: .round, lineJoin: .round, miterLimit: 1)
    }
}
