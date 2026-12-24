import CoreGraphics
import Foundation

/// Screen and export share original-pixel coordinates. Only tiles touched by
/// a stroke need a surface, a mask or an effect, regardless of page height.
public final class ImageTiles {
    private static let side = 512
    private let image: CGImage
    private let style: MosaicEffectStyle
    private let strength: MosaicGranularity
    private let strokes: [(bounds: CGRect, stroke: MosaicStroke)]
    private let ink: [(bounds: CGRect, stroke: MosaicStroke, visible: CGPath?)]
    private var caching = true
    private let cache = NSCache<NSString, CGImage>()
    private var extent: CGRect { CGRect(x: 0, y: 0, width: image.width, height: image.height) }

    public init(original: CGImage, strokes: [MosaicStroke], style: MosaicEffectStyle, granularity: MosaicGranularity) {
        self.image = original
        self.style = style
        self.strength = granularity
        let firstMask = strokes.firstIndex { !$0.isAnnotation && $0.tool != .eraser } ?? strokes.endIndex
        self.strokes = strokes[firstMask...].filter { !$0.isAnnotation }.map { (Self.bounds($0), $0) }
        let erased = StrokeErasures(strokes)
        self.ink = strokes.enumerated().compactMap { i, stroke in
            stroke.isAnnotation ? (Self.bounds(stroke), stroke, erased[i]) : nil
        }
        cache.totalCostLimit = 32 << 20
        cache.countLimit = 48
    }

    private static func bounds(_ stroke: MosaicStroke) -> CGRect {
        if let rect = stroke.rect { return rect.insetBy(dx: -1, dy: -1) }
        let r = stroke.points.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
        let pad = (stroke.tool == .arrow ? max(6, stroke.diameter * 2.5) : stroke.diameter / 2) + 2
        return r.insetBy(dx: -pad, dy: -pad)
    }

    private static func crop(_ source: CGImage, rect: CGRect) -> CGImage? {
        source.cropping(to: CGRect(x: rect.minX, y: CGFloat(source.height) - rect.maxY,
                                   width: rect.width, height: rect.height))
    }

    private func effect(_ spec: MosaicEffectSpec, in rect: CGRect, key: String) -> CGImage? {
        let id = "\(key)/\(spec.style.rawValue)/\(spec.granularity.rawValue)" as NSString
        if let hit = cache.object(forKey: id) { return hit }
        let image: CGImage?
        var retainedBytes = 0
        let source = self.image
        // Include neighbouring pixels so blur does not clamp to the tile
        // boundary. Align the mosaic lattice with the original page origin.
        switch spec.style {
        case .solid:
            image = MosaicRenderer.makeSolidImage(width: Int(rect.width), height: Int(rect.height),
                                                  granularity: spec.granularity)
        case .blur, .mosaic:
            let size = spec.style == .blur
                ? spec.granularity.blurRadius(forPixelDimensions: source.width, height: source.height)
                : spec.granularity.blockSize(forPixelDimensions: source.width, height: source.height)
            let pad = ceil(size * (spec.style == .blur ? 4 : 1)) + 4
            let area = rect.insetBy(dx: -pad, dy: -pad).intersection(extent)
            guard let patch = Self.crop(source, rect: area) else { return nil }
            let filtered = spec.style == .blur
                ? MosaicRenderer.makeBlurImage(from: patch, radius: size)
                : MosaicRenderer.makeMosaicImage(from: patch, blockSize: size, origin: area.origin, sourceHeight: source.height)
            guard let filtered else { return nil }
            retainedBytes = filtered.bytesPerRow * filtered.height
            image = Self.crop(filtered, rect: rect.offsetBy(dx: -area.minX, dy: -area.minY))
        }
        if caching, let image { cache.setObject(image, forKey: id, cost: max(retainedBytes, image.bytesPerRow * image.height)) }
        return image
    }

    private func render(_ rect: CGRect, active: MosaicStroke?) -> CGImage? {
        let key = "\(Int(rect.minX)),\(Int(rect.minY))"
        if active == nil, let hit = cache.object(forKey: key as NSString) { return hit }
        guard let original = Self.crop(image, rect: rect) else { return nil }
        var local = strokes.compactMap { $0.bounds.intersects(rect) ? $0.stroke : nil }
        if let active { local.append(active) }
        if local.isEmpty { return original }
        guard let ctx = MosaicRenderer.makeSurfaceContext(drawing: original) else { return nil }
        let complete = MosaicRenderer.renderStrokes(
            local, onto: ctx, width: original.width, height: original.height, scale: 1,
            original: original, fallbackStyle: style, fallbackGranularity: strength, origin: rect.origin
        ) { spec in self.effect(spec, in: rect, key: key) }
        guard complete, let result = ctx.makeImage() else { return nil }
        if caching, active == nil { cache.setObject(result, forKey: key as NSString, cost: result.bytesPerRow * result.height) }
        return result
    }

    /// Draw just the visible rows. Cropping uses Quartz's upper-left image
    /// origin, while the drawing surface and strokes have a lower-left origin.
    @discardableResult
    public func draw(in ctx: CGContext, imageRect: CGRect, clip: CGRect, active: MosaicStroke? = nil,
                     original: Bool = false) -> Bool {
        let scale = imageRect.width / CGFloat(image.width)
        guard scale > 0 else { return false }
        let source = CGRect(x: (clip.minX - imageRect.minX) / scale, y: (clip.minY - imageRect.minY) / scale,
                            width: clip.width / scale, height: clip.height / scale).integral.intersection(extent)
        if source.isEmpty { return true }
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.clip(to: clip)
        ctx.translateBy(x: imageRect.minX, y: imageRect.minY)
        ctx.scaleBy(x: scale, y: scale)
        // Vector ink stays above every mask and is rasterized only once,
        // including arrowheads that straddle the boundaries between tiles.
        defer {
            if !original {
                if !ink.isEmpty, let active, active.tool == .eraser {
                    let visible = CGPath(rect: source.insetBy(dx: -1, dy: -1), transform: nil)
                    ctx.addPath(visible.subtracting(StrokeErasures.outline(active)))
                    ctx.clip()
                }
                for mark in ink where mark.bounds.intersects(source) {
                    MosaicRenderer.drawAnnotation(mark.stroke, into: ctx, scale: 1, visible: mark.visible)
                }
                if let active, active.isAnnotation {
                    MosaicRenderer.drawAnnotation(active, into: ctx, scale: 1)
                }
            }
        }
        if original || (strokes.isEmpty && (active?.isAnnotation != false || active?.tool == .eraser)) {
            let area = source.insetBy(dx: -2, dy: -2).intersection(extent)
            guard let part = Self.crop(image, rect: area) else { return false }
            ctx.draw(part, in: area)
            return true
        }
        let side = Self.side
        let activeBounds = active?.isAnnotation == false ? active.map(Self.bounds) ?? .null : .null
        let x0 = Int(source.minX) / side * side, y0 = Int(source.minY) / side * side
        for y in stride(from: y0, to: Int(source.maxY), by: side) {
            for x in stride(from: x0, to: Int(source.maxX), by: side) {
                let tile = CGRect(x: x, y: y, width: side, height: side).intersection(extent)
                let area = tile.insetBy(dx: -2, dy: -2).intersection(extent)
                let complete = autoreleasepool {
                    guard let part = render(area, active: area.intersects(activeBounds) ? active : nil) else { return false }
                    ctx.saveGState()
                    ctx.setShouldAntialias(false)
                    ctx.clip(to: tile)
                    ctx.draw(part, in: area)
                    ctx.restoreGState()
                    return true
                }
                if !complete { return false }
            }
        }
        return true
    }

    func export(crop: NormalizedCropRect) -> CGImage? {
        caching = false // No tile is visited twice during export.
        defer { caching = true }
        let area = crop.pixelRect(width: image.width, height: image.height)
        guard let context = MosaicRenderer.makeRGBAContext(width: Int(area.width), height: Int(area.height),
                                                           space: image.colorSpace) else { return nil }
        context.translateBy(x: -area.minX, y: -area.minY)
        guard draw(in: context, imageRect: extent, clip: area) else { return nil }
        return context.makeImage()
    }
}
