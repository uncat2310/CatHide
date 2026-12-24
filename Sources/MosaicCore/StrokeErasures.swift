import CoreGraphics

/// Preserve the original strokes for undo. Only a mark touched by a later
/// eraser needs a replacement outline. No full-page alpha layer on long images.
public struct StrokeErasures {
    private var visible: [Int: CGPath] = [:]
    public subscript(index: Int) -> CGPath? { visible[index] }
    public var isEmpty: Bool { visible.isEmpty }

    public init(_ marks: [MosaicStroke] = [], includeMosaic: Bool = false) {
        for i in marks.indices where marks[i].tool == .eraser {
            apply(marks[i], to: marks[..<i], includeMosaic: includeMosaic)
        }
    }

    /// The editor composites masking in tiles. The capture overlay can cut
    /// its own vector mask here as well, without modifying the frozen image.
    @discardableResult
    public mutating func apply(_ eraser: MosaicStroke, to marks: ArraySlice<MosaicStroke>,
                               includeMosaic: Bool = false) -> Bool {
        guard eraser.tool == .eraser, !marks.isEmpty else { return false }
        let wipe = Self.outline(eraser)
        let area = wipe.boundingBoxOfPath
        var changed = false
        for i in marks.indices {
            let mark = marks[i]
            guard mark.isAnnotation || (includeMosaic && mark.tool == .mosaic) else { continue }
            let radius = mark.diameter * (mark.tool == .arrow ? 2.5 : 0.5)
            let bounds = mark.points.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
            guard bounds.insetBy(dx: -radius, dy: -radius).intersects(area) else { continue }
            let shape = visible[i] ?? Self.outline(mark)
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
