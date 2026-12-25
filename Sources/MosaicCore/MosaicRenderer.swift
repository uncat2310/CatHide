import AppKit
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum MosaicRenderError: LocalizedError {
    case invalidImageFile
    case failedToEncodeImage

    public var errorDescription: String? {
        switch self {
        case .invalidImageFile:
            "无法读取图片，请检查文件格式或文件是否损坏。"
        case .failedToEncodeImage:
            "无法导出图片。"
        }
    }
}

private final class SendableCIContext: @unchecked Sendable {
    let context: CIContext

    init() {
        // Core Image's default working space (extended linear sRGB) holds Display P3 colours
        // too; each output names its own colour space.
        self.context = CIContext(options: [
            .useSoftwareRenderer: false,
            .cacheIntermediates: false
        ])
    }
}

public enum MosaicRenderer {
    private static let sharedCIContext = SendableCIContext()

    private static var ciContext: CIContext {
        sharedCIContext.context
    }

    private static var srgbColorSpace: CGColorSpace {
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }

    /// The colour space pictures are kept in: their own when it is an ordinary RGB one
    /// (sRGB, Display P3, Adobe RGB…), so wide-gamut photos and illustrations keep their
    /// colours; sRGB for anything else (grey, CMYK, extended/HDR).
    public static func workingColorSpace(for space: CGColorSpace?) -> CGColorSpace {
        guard let space, space.model == .rgb, space.supportsOutput, !space.isHDR(),
              space.name.map({ !($0 as String).lowercased().contains("extended") }) ?? true else {
            return srgbColorSpace
        }
        return space
    }

    static func makeRGBAContext(width: Int, height: Int, space: CGColorSpace? = nil) -> CGContext? {
        guard width > 0, height > 0 else { return nil }
        let wanted = space ?? srgbColorSpace
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        return CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: wanted, bitmapInfo: info)
            ?? CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: srgbColorSpace, bitmapInfo: info)
    }

    public static func loadOrientedImage(from url: URL) throws -> CGImage {
        try loadOrientedImage(from: url, pixelLimit: .max)
    }

    static func loadOrientedImage(from url: URL, pixelLimit: Int, quarterTurns: Int = 0) throws -> CGImage {
        guard let ciImage = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]),
              let rendered = renderNormalizedCGImage(from: oriented(ciImage, quarterTurns), pixelLimit: pixelLimit) else {
            throw MosaicRenderError.invalidImageFile
        }
        return rendered
    }

    public static func loadOrientedImage(from data: Data) -> CGImage? {
        guard let ciImage = CIImage(data: data, options: [.applyOrientationProperty: true]) else {
            return nil
        }
        return renderNormalizedCGImage(from: ciImage)
    }

    private static func renderNormalizedCGImage(from ciImage: CIImage, pixelLimit: Int = .max) -> CGImage? {
        let extent = ciImage.extent.integral
        guard !extent.isEmpty, extent.width > 0, extent.height > 0,
              extent.width * extent.height <= CGFloat(pixelLimit) else {
            return nil
        }
        return ciContext.createCGImage(ciImage, from: extent, format: .RGBA8, colorSpace: workingColorSpace(for: ciImage.colorSpace))
    }

    public static func normalizeImage(_ nsImage: NSImage) -> CGImage? {
        var sourceCGImage: CGImage?

        if let bestRep = nsImage.representations
            .compactMap({ $0 as? NSBitmapImageRep })
            .max(by: { ($0.pixelsWide * $0.pixelsHigh) < ($1.pixelsWide * $1.pixelsHigh) }),
           let repCG = bestRep.cgImage {
            sourceCGImage = repCG
        } else if let directCG = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            sourceCGImage = directCG
        }

        if let cgImage = sourceCGImage {
            let width = cgImage.width
            let height = cgImage.height
            guard let ctx = makeRGBAContext(width: width, height: height, space: workingColorSpace(for: cgImage.colorSpace)) else {
                return cgImage
            }
            ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return ctx.makeImage() ?? cgImage
        }

        let width = max(1, Int(nsImage.size.width.rounded()))
        let height = max(1, Int(nsImage.size.height.rounded()))
        guard let ctx = makeRGBAContext(width: width, height: height) else {
            return nil
        }
        ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        nsImage.draw(in: NSRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()
    }

    public static func makePreviewImage(from image: CGImage, maxDimension: CGFloat = 2048) -> (image: CGImage, scale: CGFloat) {
        let maxSide = max(image.width, image.height)
        guard maxSide > Int(maxDimension), maxDimension > 0 else {
            return (image, 1.0)
        }
        let scale = maxDimension / CGFloat(maxSide)
        let targetWidth = max(1, Int((CGFloat(image.width) * scale).rounded()))
        let targetHeight = max(1, Int((CGFloat(image.height) * scale).rounded()))

        guard let ctx = makeRGBAContext(width: targetWidth, height: targetHeight, space: image.colorSpace) else {
            return (image, 1.0)
        }
        ctx.interpolationQuality = .high
        ctx.clear(CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        guard let scaled = ctx.makeImage() else {
            return (image, 1.0)
        }
        return (scaled, CGFloat(targetWidth) / CGFloat(image.width))
    }

    public static func makeMosaicImage(from image: CGImage, blockSize: CGFloat,
                                       origin: CGPoint = .zero, sourceHeight: Int? = nil) -> CGImage? {
        let ciImage = CIImage(cgImage: image)
        let extent = ciImage.extent
        guard !extent.isEmpty else { return nil }

        guard let filter = CIFilter(name: "CIPixellate") else {
            return nil
        }
        filter.setValue(ciImage.clampedToExtent(), forKey: kCIInputImageKey)
        // Align to the top-left of the original page on both platforms.
        // Core Image uses a bottom-left origin. Reduce the phase to one block
        // so a tile near the bottom of a long page keeps pixel precision.
        let side = max(2.0, blockSize)
        let top = CGFloat(sourceHeight ?? image.height) - origin.y
        let anchor = CIVector(x: (-origin.x).truncatingRemainder(dividingBy: side),
                              y: top.truncatingRemainder(dividingBy: side))
        filter.setValue(side, forKey: kCIInputScaleKey)
        filter.setValue(anchor, forKey: kCIInputCenterKey)

        guard let output = filter.outputImage?.cropped(to: extent) else {
            return nil
        }
        return ciContext.createCGImage(output, from: extent, format: .RGBA8, colorSpace: workingColorSpace(for: image.colorSpace))
    }

    public static func makeBlurImage(from image: CGImage, radius: CGFloat) -> CGImage? {
        let ciImage = CIImage(cgImage: image)
        let extent = ciImage.extent
        guard !extent.isEmpty else { return nil }

        guard let filter = CIFilter(name: "CIGaussianBlur") else {
            return nil
        }
        filter.setValue(ciImage.clampedToExtent(), forKey: kCIInputImageKey)
        filter.setValue(max(1.5, radius), forKey: kCIInputRadiusKey)

        guard let output = filter.outputImage?.cropped(to: extent) else {
            return nil
        }
        return ciContext.createCGImage(output, from: extent, format: .RGBA8, colorSpace: workingColorSpace(for: image.colorSpace))
    }

    public static func makeSolidImage(width: Int, height: Int, granularity: MosaicGranularity) -> CGImage? {
        guard let ctx = makeRGBAContext(width: width, height: height) else {
            return nil
        }
        let grayValue: CGFloat = switch granularity {
        case .fine: 0.08
        case .medium: 0.52
        case .coarse: 0.94
        }
        ctx.setFillColor(CGColor(red: grayValue, green: grayValue, blue: grayValue, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    public static func makeEffectImage(
        from image: CGImage,
        style: MosaicEffectStyle,
        granularity: MosaicGranularity,
        originalWidth: Int,
        originalHeight: Int,
        previewScale: CGFloat = 1.0
    ) -> CGImage? {
        switch style {
        case .mosaic:
            let blockSize = granularity.blockSize(forPixelDimensions: originalWidth, height: originalHeight)
            return makeMosaicImage(from: image, blockSize: max(2.0, blockSize * previewScale))
        case .blur:
            let radius = granularity.blurRadius(forPixelDimensions: originalWidth, height: originalHeight)
            return makeBlurImage(from: image, radius: max(1.5, radius * previewScale))
        case .solid:
            return makeSolidImage(width: image.width, height: image.height, granularity: granularity)
        }
    }

    public static func rotateImage(_ image: CGImage, quarterTurns: Int) -> CGImage {
        rotated(image, quarterTurns: quarterTurns) ?? image
    }

    // Keep the transform in the image pipeline. Drawing the entire rotated
    // bitmap into a context can allocate several full pages for one viewport.
    private static func oriented(_ image: CIImage, _ quarterTurns: Int) -> CIImage {
        switch (quarterTurns % 4 + 4) % 4 {
        case 1: image.oriented(.right)
        case 2: image.oriented(.down)
        case 3: image.oriented(.left)
        default: image
        }
    }

    static func rotated(_ image: CGImage, quarterTurns: Int) -> CGImage? {
        guard quarterTurns % 4 != 0 else { return image }
        return renderNormalizedCGImage(from: oriented(CIImage(cgImage: image), quarterTurns))
    }

    public static func cropImage(_ image: CGImage, normalizedCrop: NormalizedCropRect) -> CGImage {
        guard !normalizedCrop.isFull else { return image }
        let cropRect = normalizedCrop.cgImageCroppingRect(width: image.width, height: image.height)
        return image.cropping(to: cropRect) ?? image
    }

    public static func makeMaskContext(width: Int, height: Int) -> CGContext? {
        guard let ctx = makeRGBAContext(width: width, height: height) else {
            return nil
        }
        ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx
    }

    public static func makeSurfaceContext(drawing image: CGImage) -> CGContext? {
        guard let ctx = makeRGBAContext(width: image.width, height: image.height, space: image.colorSpace) else {
            return nil
        }
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        ctx.clear(rect)
        ctx.draw(image, in: rect)
        return ctx
    }

    private static func configureStrokeStyle(
        tool: MosaicTool,
        diameter: CGFloat,
        scale: CGFloat,
        in context: CGContext
    ) -> CGFloat {
        let scaledDiameter = max(1, diameter * scale)
        switch tool {
        case .mosaic, .rectangle, .pen, .arrow:
            context.setBlendMode(.normal)
            let white = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
            context.setStrokeColor(white)
            context.setFillColor(white)
        case .eraser:
            context.setBlendMode(.clear)
            let clear = CGColor(red: 0, green: 0, blue: 0, alpha: 0)
            context.setStrokeColor(clear)
            context.setFillColor(clear)
        }
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.setLineWidth(scaledDiameter)
        return scaledDiameter
    }

    public static func drawSegment(
        from p0: CGPoint,
        to p1: CGPoint,
        tool: MosaicTool,
        diameter: CGFloat,
        into context: CGContext,
        scale: CGFloat
    ) {
        let a = CGPoint(x: p0.x * scale, y: p0.y * scale)
        let b = CGPoint(x: p1.x * scale, y: p1.y * scale)

        context.saveGState()
        let scaledDiameter = configureStrokeStyle(tool: tool, diameter: diameter, scale: scale, in: context)

        if hypot(b.x - a.x, b.y - a.y) < 0.01 {
            let radius = scaledDiameter / 2.0
            context.fillEllipse(in: CGRect(
                x: a.x - radius,
                y: a.y - radius,
                width: scaledDiameter,
                height: scaledDiameter
            ))
        } else {
            context.beginPath()
            context.move(to: a)
            context.addLine(to: b)
            context.strokePath()
        }
        context.restoreGState()
    }

    public static func drawMaskSegment(
        from p0: CGPoint,
        to p1: CGPoint,
        diameter: CGFloat,
        into context: CGContext,
        scale: CGFloat
    ) {
        drawSegment(from: p0, to: p1, tool: .mosaic, diameter: diameter, into: context, scale: scale)
    }

    public static func drawStroke(_ stroke: MosaicStroke, into context: CGContext, scale: CGFloat) {
        drawStroke(stroke, as: stroke.tool, into: context, scale: scale)
    }

    public static func drawMaskStroke(_ stroke: MosaicStroke, into context: CGContext, scale: CGFloat) {
        drawStroke(stroke, as: .mosaic, into: context, scale: scale)
    }

    private static func drawStroke(_ stroke: MosaicStroke, as tool: MosaicTool, into context: CGContext, scale: CGFloat) {
        if let rect = stroke.rect {
            context.saveGState()
            context.setBlendMode(tool == .eraser ? .clear : .normal)
            let fillColor = tool == .eraser
                ? CGColor(red: 0, green: 0, blue: 0, alpha: 0)
                : CGColor(red: 1, green: 1, blue: 1, alpha: 1)
            context.setFillColor(fillColor)
            context.fill(CGRect(
                x: rect.minX * scale,
                y: rect.minY * scale,
                width: rect.width * scale,
                height: rect.height * scale
            ))
            context.restoreGState()
            return
        }

        guard let first = stroke.points.first else { return }

        if stroke.points.count == 1 {
            drawSegment(
                from: first,
                to: first,
                tool: tool,
                diameter: stroke.diameter,
                into: context,
                scale: scale
            )
            return
        }

        context.saveGState()
        _ = configureStrokeStyle(tool: tool, diameter: stroke.diameter, scale: scale, in: context)

        context.beginPath()
        context.move(to: CGPoint(x: first.x * scale, y: first.y * scale))
        for point in stroke.points.dropFirst() {
            context.addLine(to: CGPoint(x: point.x * scale, y: point.y * scale))
        }
        context.strokePath()
        context.restoreGState()
    }

    public static func applyMaskedSource(
        _ source: CGImage,
        mask: CGImage,
        into context: CGContext,
        in rect: CGRect,
        maskRect: CGRect? = nil
    ) {
        let coverage = maskRect ?? rect
        context.saveGState()
        context.setBlendMode(.destinationOut)
        context.draw(mask, in: coverage)
        context.restoreGState()

        context.saveGState()
        context.clip(to: coverage, mask: mask)
        context.setBlendMode(.plusLighter)
        context.draw(source, in: rect)
        context.restoreGState()
    }

    private enum StrokeSourceKey: Equatable {
        case original
        case effect(MosaicEffectSpec)
    }

    @discardableResult
    public static func renderStrokes(
        _ strokes: [MosaicStroke],
        onto context: CGContext,
        width: Int,
        height: Int,
        scale: CGFloat,
        original: CGImage,
        fallbackStyle: MosaicEffectStyle,
        fallbackGranularity: MosaicGranularity,
        origin: CGPoint = .zero,
        effectImageProvider: (MosaicEffectSpec) -> CGImage?
    ) -> Bool {
        let all = strokes
        let strokes = strokes.filter { !$0.isAnnotation }
        // Ink stays above masking. Erasers touch only earlier strokes.
        defer {
            if all.count != strokes.count {
                let erased = StrokeErasures(all)
                context.saveGState()
                context.translateBy(x: -origin.x, y: -origin.y)
                for i in all.indices where all[i].isAnnotation {
                    drawAnnotation(all[i], into: context, scale: scale, visible: erased[i])
                }
                context.restoreGState()
            }
        }
        guard !strokes.isEmpty else { return true }

        let fullRect = CGRect(x: 0, y: 0, width: width, height: height)

        func sourceKey(for stroke: MosaicStroke) -> StrokeSourceKey {
            if stroke.tool == .eraser {
                return .original
            }
            return .effect(
                stroke.resolvedEffectSpec(
                    fallbackStyle: fallbackStyle,
                    fallbackGranularity: fallbackGranularity
                )
            )
        }

        var index = 0
        while index < strokes.count {
            let key = sourceKey(for: strokes[index])
            var runEnd = index + 1
            while runEnd < strokes.count && sourceKey(for: strokes[runEnd]) == key {
                runEnd += 1
            }

            // Allocate only the pixels this run can touch. The source still
            // uses the full tile, keeping the blur and mosaic lattice aligned.
            let run = strokes[index..<runEnd]
            index = runEnd
            let box = run.reduce(CGRect.null) { $0.union($1.paintBounds) }
                .applying(CGAffineTransform(scaleX: scale, y: scale))
                .offsetBy(dx: -origin.x, dy: -origin.y)
                .insetBy(dx: -1, dy: -1).integral.intersection(fullRect)
            guard !box.isEmpty else { continue }
            guard let mask = makeMaskContext(width: Int(box.width), height: Int(box.height)) else { return false }
            mask.translateBy(x: -origin.x - box.minX, y: -origin.y - box.minY)
            for stroke in run { drawMaskStroke(stroke, into: mask, scale: scale) }
            guard let maskImage = mask.makeImage() else { return false }
            let sourceImage: CGImage?
            switch key {
            case .original: sourceImage = original
            case .effect(let spec): sourceImage = effectImageProvider(spec)
            }
            guard let sourceImage else { return false }
            applyMaskedSource(sourceImage, mask: maskImage, into: context, in: fullRect, maskRect: box)
        }
        return true
    }

    // MARK: - Ink (pen and arrow)

    /// The head follows the tangent at the end of the curve. No fixed minimum:
    /// a fine arrow keeps its proportions at every export and display scale.
    public static func arrowPaths(from a: CGPoint, to b: CGPoint, width: CGFloat, control: CGPoint? = nil)
        -> (shaft: CGPath, head: CGPath, width: CGFloat) {
        let tail = control ?? a
        let dx = b.x - tail.x, dy = b.y - tail.y
        let tangent = max(0.0001, hypot(dx, dy))
        let ux = dx / tangent, uy = dy / tangent
        let headLength = min(hypot(b.x - a.x, b.y - a.y) * 0.68, tangent, width * 5)
        let half = headLength * 0.5
        let base = CGPoint(x: b.x - ux * headLength * 0.85, y: b.y - uy * headLength * 0.85)
        let back = CGPoint(x: b.x - ux * headLength, y: b.y - uy * headLength)
        let shaft = CGMutablePath()
        shaft.move(to: a)
        if let control { shaft.addQuadCurve(to: base, control: control) }
        else { shaft.addLine(to: base) }
        let head = CGMutablePath()
        head.move(to: b)
        head.addLine(to: CGPoint(x: back.x - uy * half, y: back.y + ux * half))
        head.addLine(to: base)
        head.addLine(to: CGPoint(x: back.x + uy * half, y: back.y - ux * half))
        head.closeSubpath()
        // A short arrow still needs a visible point, even with a large preset.
        return (shaft, head, min(width, headLength * 0.4))
    }

    /// Draws a pen or arrow stroke. Points are in original pixels; `scale` maps them into
    /// the context (the preview is smaller than the original).
    public static func drawAnnotation(_ stroke: MosaicStroke, into context: CGContext, scale: CGFloat,
                                      visible: CGPath? = nil) {
        guard stroke.isAnnotation, let first = stroke.points.first else { return }
        let color = (stroke.color ?? .red).cgColor
        let width = max(1, stroke.diameter * scale)
        func p(_ q: CGPoint) -> CGPoint { CGPoint(x: q.x * scale, y: q.y * scale) }

        context.saveGState()
        context.setBlendMode(.normal)
        context.setStrokeColor(color)
        context.setFillColor(color)
        if let visible {
            context.scaleBy(x: scale, y: scale)
            context.addPath(visible)
            context.fillPath()
            context.restoreGState()
            return
        }
        context.setLineWidth(width)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        switch stroke.tool {
        case .arrow:
            if let last = stroke.points.last, stroke.points.count >= 2, hypot(last.x - first.x, last.y - first.y) > 0.5 {
                let parts = arrowPaths(from: p(first), to: p(last), width: width,
                                       control: stroke.points.count == 3 ? p(stroke.points[1]) : nil)
                context.setLineWidth(parts.width)
                context.addPath(parts.shaft)
                context.strokePath()
                context.addPath(parts.head)
                context.fillPath()
            }
        default:
            if stroke.points.count == 1 {
                let c = p(first)
                context.fillEllipse(in: CGRect(x: c.x - width / 2, y: c.y - width / 2, width: width, height: width))
            } else {
                context.beginPath()
                context.move(to: p(first))
                for q in stroke.points.dropFirst() {
                    context.addLine(to: p(q))
                }
                context.strokePath()
            }
        }
        context.restoreGState()
    }

    public static func composite(original: CGImage, mosaic: CGImage, mask: CGImage) -> CGImage? {
        let width = original.width
        let height = original.height
        let rect = CGRect(x: 0, y: 0, width: width, height: height)

        guard let ctx = makeRGBAContext(width: width, height: height, space: original.colorSpace) else {
            return nil
        }
        ctx.clear(rect)
        ctx.draw(original, in: rect)

        ctx.saveGState()
        ctx.clip(to: rect, mask: mask)
        ctx.draw(mosaic, in: rect)
        ctx.restoreGState()

        return ctx.makeImage()
    }

    public static func renderFinalImage(
        original: CGImage,
        strokes: [MosaicStroke],
        granularity: MosaicGranularity,
        style: MosaicEffectStyle = .mosaic,
        cropRect: NormalizedCropRect = .full
    ) -> CGImage? {
        if strokes.isEmpty {
            if cropRect.isFull { return original }
            return original.cropping(to: cropRect.cgImageCroppingRect(width: original.width, height: original.height))
        }
        return ImageTiles(original: original, strokes: strokes, style: style, granularity: granularity)
            .export(crop: cropRect)
    }

    static func flattenedOnWhite(_ image: CGImage) -> CGImage {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return image
        default: break
        }
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard let ctx = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: workingColorSpace(for: image.colorSpace),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return image }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(rect)
        ctx.draw(image, in: rect)
        return ctx.makeImage() ?? image
    }

    public static func encodeImage(
        _ image: CGImage,
        format: ExportFormat,
        jpegQuality: CGFloat = 0.92,
        stripMetadata: Bool = true,
        sourceMetadataURL: URL? = nil
    ) -> Data? {
        let data = NSMutableData()
        let utType: UTType = switch format {
        case .png: .png
        case .jpeg: .jpeg
        }

        guard let destination = CGImageDestinationCreateWithData(data, utType.identifier as CFString, 1, nil) else {
            return nil
        }

        var options: [CFString: Any] = [:]
        var image = image
        if format == .jpeg {
            options[kCGImageDestinationLossyCompressionQuality] = jpegQuality
            // JPEG has no transparency: put see-through parts on white, not black.
            image = flattenedOnWhite(image)
        }

        if !stripMetadata,
           let sourceMetadataURL,
           let source = CGImageSourceCreateWithURL(sourceMetadataURL as CFURL, nil),
           let rawProps = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            var filtered = rawProps
            filtered[kCGImagePropertyOrientation] = 1
            filtered.removeValue(forKey: kCGImagePropertyPixelWidth)
            filtered.removeValue(forKey: kCGImagePropertyPixelHeight)
            for (key, value) in filtered {
                options[key] = value
            }
        }

        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return data as Data
    }

    public static func collectImageURLs(from urls: [URL]) -> [URL] {
        let fm = FileManager.default
        var seenPaths = Set<String>()
        var collected: [URL] = []

        func isImageFile(_ url: URL) -> Bool {
            if let values = try? url.resourceValues(forKeys: [.contentTypeKey, .isRegularFileKey]),
               values.isRegularFile == true,
               let type = values.contentType {
                return type.conforms(to: .image) || type.conforms(to: .pdf)
            }
            if let extType = UTType(filenameExtension: url.pathExtension) {
                return extType.conforms(to: .image) || extType.conforms(to: .pdf)
            }
            return false
        }

        func appendIfImage(_ url: URL) {
            let normalized = url.standardizedFileURL
            guard isImageFile(normalized) else { return }
            if seenPaths.insert(normalized.path).inserted {
                collected.append(normalized)
            }
        }

        for url in urls {
            var isDirectory: ObjCBool = false
            if fm.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
                let children = (try? fm.contentsOfDirectory(
                    at: url,
                    includingPropertiesForKeys: [.isRegularFileKey, .contentTypeKey, .isHiddenKey],
                    options: [.skipsHiddenFiles, .skipsPackageDescendants]
                )) ?? []
                for child in children {
                    appendIfImage(child)
                }
            } else {
                appendIfImage(url)
            }
        }

        return collected.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
    }

    public static func makeThumbnail(from url: URL, maxPixelSize: Int = 140) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(32, maxPixelSize),
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    public static func makeThumbnail(from image: CGImage, maxPixelSize: Int = 140) -> CGImage? {
        makePreviewImage(from: image, maxDimension: CGFloat(max(32, maxPixelSize))).image
    }

    public static func resolvedImageFileName(
        suggestedName: String?,
        fileURL: URL? = nil,
        preferredExtension: String = "png"
    ) -> String {
        let trimmedExt = preferredExtension.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let fallbackExt = trimmedExt.isEmpty ? "png" : trimmedExt

        if let suggested = suggestedName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !suggested.isEmpty {
            let existingExt = (suggested as NSString).pathExtension
            if !existingExt.isEmpty {
                return suggested
            }
            if let urlExt = fileURL?.pathExtension.trimmingCharacters(in: .whitespacesAndNewlines),
               !urlExt.isEmpty {
                return "\(suggested).\(urlExt.lowercased())"
            }
            return "\(suggested).\(fallbackExt)"
        }

        if let urlName = fileURL?.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines),
           !urlName.isEmpty {
            if (urlName as NSString).pathExtension.isEmpty {
                return "\(urlName).\(fallbackExt)"
            }
            return urlName
        }

        return "未命名.\(fallbackExt)"
    }
}
