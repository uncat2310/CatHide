import AppKit
import MosaicCore

/// Effects use only the selected pixels. Each style shares one texture across
/// its strokes. A solid cover needs no bitmap. Order matters at crossings.
@MainActor
final class CaptureMasks {
    let layer = CALayer()
    private var textures: [MosaicEffectStyle: CGImage] = [:]
    private var selection = CGRect.zero
    private var runs: [(style: MosaicEffectStyle, path: CGMutablePath)] = []
    private var live: CAShapeLayer?
    private let black = CGColor(red: 0.08, green: 0.08, blue: 0.08, alpha: 1)

    func reset() {
        layer.sublayers = nil
        live = nil
        runs.removeAll()
        textures.removeAll()
        selection = .zero
    }

    /// Moving a selection can reveal more of a clipped mark. Use a temporary
    /// opaque cover until mouse-up rebuilds the filters for the new crop.
    func resizeCover(to rect: CGRect) {
        guard !selection.isEmpty, selection != rect else { return }
        for paint in layer.sublayers ?? [] {
            paint.frame = rect
            paint.mask?.bounds = rect
            paint.contents = nil
            paint.backgroundColor = black
        }
    }

    func update(_ marks: [MosaicStroke], erased: StrokeErasures, drawing: MosaicStroke?,
                selection rect: CGRect?, scale: CGFloat, source: () -> CGImage?) {
        let drawing = drawing?.tool == .mosaic ? drawing : nil
        guard let rect, drawing != nil || marks.contains(where: { $0.tool == .mosaic }) else {
            if !selection.isEmpty { reset() }
            return
        }
        if rect != selection { reset(); selection = rect }
        live = nil
        runs.removeAll(keepingCapacity: true)
        for (i, mark) in marks.enumerated() where mark.tool == .mosaic {
            let shape = erased[i] ?? StrokeErasures.outline(mark).normalized()
            if shape.isEmpty { continue }
            let style = mark.effectStyle ?? .solid
            if runs.last?.style != style { runs.append((style, CGMutablePath())) }
            runs.last?.path.addPath(shape)
        }
        var styles = runs.map(\.style)
        if let drawing { styles.append(drawing.effectStyle ?? .solid) }
        textures = textures.filter { styles.contains($0.key) }
        let previous = layer.sublayers ?? []
        var next: [CALayer] = []
        for (i, style) in styles.enumerated() {
            let paint = i < previous.count ? previous[i] : CALayer()
            paint.frame = rect
            paint.magnificationFilter = .nearest
            if style != .solid, textures[style] == nil, let base = source() {
                textures[style] = MosaicRenderer.makeEffectImage(from: base, style: style, granularity: .medium,
                    originalWidth: base.width, originalHeight: base.height)
            }
            // A failed filter must never silently output an unmasked screenshot.
            paint.contents = textures[style]
            paint.backgroundColor = textures[style] == nil ? black : nil
            let mask = paint.mask as? CAShapeLayer ?? CAShapeLayer()
            // Paths use screen coordinates. A nonzero bounds origin keeps
            // their backing store the size of the selection, even at 2×.
            mask.anchorPoint = .zero
            mask.position = .zero
            mask.bounds = rect
            mask.contentsScale = scale
            if i < runs.count {
                mask.fillColor = NSColor.black.cgColor
                mask.strokeColor = nil
                mask.path = runs[i].path
            } else {
                live = mask
            }
            paint.mask = mask
            next.append(paint)
        }
        layer.sublayers = next
        if let drawing { preview(drawing) }
    }

    /// While dragging only the current path changes.
    func preview(_ mark: MosaicStroke) {
        guard let live else { return }
        if mark.points.count <= 1 {
            live.fillColor = NSColor.black.cgColor
            live.strokeColor = nil
            live.path = StrokeErasures.outline(mark)
        } else {
            live.fillColor = nil
            live.strokeColor = NSColor.black.cgColor
            live.lineWidth = mark.diameter
            live.lineCap = .round
            live.lineJoin = .round
            live.path = CaptureInk.polyline(mark.points)
        }
    }

    func paint(in context: CGContext) {
        for run in runs {
            context.saveGState()
            context.addPath(run.path)
            context.clip()
            if let image = textures[run.style] {
                context.draw(image, in: selection)
            } else {
                context.setFillColor(black)
                context.fill(selection)
            }
            context.restoreGState()
        }
    }
}
