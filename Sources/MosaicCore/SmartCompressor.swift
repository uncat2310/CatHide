import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Picks the smallest file that still looks the same: screenshots of apps and text stay PNG
/// (lossless, a palette when there are few colours), photos become JPEG at the lowest quality
/// that keeps them visually unchanged. Everything uses ImageIO, no third-party encoder.
public enum SmartCompressor {
    public enum Format: Equatable, Sendable {
        case png
        case pngPalette(colors: Int)
        case jpeg(quality: Double)

        public var fileExtension: String {
            switch self {
            case .png, .pngPalette: "png"
            case .jpeg: "jpg"
            }
        }

        public var utType: UTType {
            switch self {
            case .png, .pngPalette: .png
            case .jpeg: .jpeg
            }
        }

        public var title: String {
            switch self {
            case .png: "PNG（无损）"
            case .pngPalette(let n): "PNG · \(n) 色（无损）"
            case .jpeg(let q): "JPEG（有损）· 质量 \(Int((q * 100).rounded()))%"
            }
        }
    }

    public enum Content: Equatable, Sendable {
        /// App windows, text, charts: large flat areas and sharp edges.
        case graphic
        /// Photos and gradients.
        case photo

        public var title: String {
            switch self {
            case .graphic: "界面 / 文字截图"
            case .photo: "照片类图片"
            }
        }
    }

    public struct Result: Sendable {
        public let data: Data
        public let format: Format
        public let content: Content
        public let width: Int
        public let height: Int
        /// Size of the plain lossless PNG of the input, for the before/after comparison.
        public let originalBytes: Int

        public var bytes: Int { data.count }
        public var savedFraction: Double {
            originalBytes > 0 ? max(0, 1 - Double(bytes) / Double(originalBytes)) : 0
        }
    }

    /// Minimum PSNR (dB) a JPEG must keep. Text edges show artefacts first, so graphics need more.
    static let photoPSNR = 37.0
    static let graphicPSNR = 42.0
    static let jpegQualities: [Double] = [0.92, 0.86, 0.8, 0.74, 0.68, 0.6]

    /// - Parameter halveSize: also scale to half the pixel size, e.g. a Retina screenshot to 1x.
    public static func compress(_ input: CGImage, halveSize: Bool = false, knownOriginalBytes: Int? = nil) -> Result? {
        guard !Task.isCancelled else { return nil }
        let image: CGImage
        if halveSize, input.width >= 2, input.height >= 2,
           let half = resized(input, width: input.width / 2, height: input.height / 2) {
            image = half
        } else {
            image = input
        }
        guard let png = MosaicRenderer.encodeImage(image, format: .png, stripMetadata: true) else { return nil }
        let originalSize: Int
        if image === input { originalSize = png.count }
        else if let knownOriginalBytes { originalSize = knownOriginalBytes }
        else if let bytes = MosaicRenderer.encodeImage(input, format: .png, stripMetadata: true)?.count {
            originalSize = bytes
        } else { return nil }
        guard !Task.isCancelled, let pixels = RGBAPixels(image) else { return nil }
        let content = classify(pixels)
        var best: (data: Data, format: Format) = (png, .png)
        if pixels.isOpaque, let palette = palettePNG(pixels), palette.data.count < best.data.count {
            best = (palette.data, .pngPalette(colors: palette.colors))
        } else if pixels.isOpaque, !Task.isCancelled, max(image.width, image.height) <= 65_535 {
            let limit = Double(png.count) * (content == .photo ? 0.9 : 0.5)
            if let jpeg = bestJPEG(image, pixels: pixels, content: content, limit: limit) {
                best = (jpeg.data, .jpeg(quality: jpeg.quality))
            }
        }
        guard !Task.isCancelled else { return nil }
        return Result(
            data: best.data,
            format: best.format,
            content: content,
            width: image.width,
            height: image.height,
            originalBytes: originalSize
        )
    }

    // MARK: - Analysis

    /// Share of pixels equal to their right-hand neighbour: about 0.7+ for app screenshots,
    /// well under 0.2 for photos.
    static func flatRatio(_ px: RGBAPixels) -> Double {
        var same = 0
        var total = 0
        let step = max(1, px.height / 400)
        for y in stride(from: 0, to: px.height, by: step) {
            let row = y * px.width
            for x in 0..<(px.width - 1) {
                if px.data[row + x] == px.data[row + x + 1] { same += 1 }
                total += 1
            }
        }
        return total > 0 ? Double(same) / Double(total) : 1
    }

    static func classify(_ px: RGBAPixels) -> Content {
        flatRatio(px) >= 0.45 ? .graphic : .photo
    }

    // MARK: - Palette PNG (lossless, only when the image already has ≤ 256 colours)

    static func palettePNG(_ px: RGBAPixels) -> (data: Data, colors: Int)? {
        var index: [UInt32: UInt8] = [:]
        index.reserveCapacity(256)
        var table: [UInt32] = []
        // Reject true-colour images before committing a full index plane.
        for c in px.data where index[c] == nil {
            guard table.count < 256 else { return nil }
            index[c] = UInt8(table.count)
            table.append(c)
        }
        guard !Task.isCancelled else { return nil }
        var indices = Data(count: px.data.count)
        indices.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            for i in px.data.indices { bytes[i] = index[px.data[i]]! }
        }
        var rgb = [UInt8]()
        rgb.reserveCapacity(table.count * 3)
        for c in table {
            rgb.append(UInt8(c & 0xFF))
            rgb.append(UInt8((c >> 8) & 0xFF))
            rgb.append(UInt8((c >> 16) & 0xFF))
        }
        guard let base = CGColorSpace(name: CGColorSpace.sRGB),
              let space = CGColorSpace(indexedBaseSpace: base, last: table.count - 1, colorTable: rgb),
              let provider = CGDataProvider(data: indices as CFData),
              let indexed = CGImage(
                  width: px.width,
                  height: px.height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 8,
                  bytesPerRow: px.width,
                  space: space,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              ),
              let data = encode(indexed, type: .png, quality: nil) else { return nil }
        return (data, table.count)
    }

    // MARK: - JPEG search

    static func bestJPEG(_ image: CGImage, pixels: RGBAPixels, content: Content, limit: Double)
        -> (data: Data, quality: Double)? {
        let target = content == .photo ? photoPSNR : graphicPSNR
        // Try the smallest candidate first. If it cannot save enough bytes,
        // avoid decoding it or trying five more copies of the same screenshot.
        var lo = 0, hi = jpegQualities.count - 1
        var chosen: (Data, Double)?
        var index = hi
        while lo <= hi && !Task.isCancelled {
            let q = jpegQualities[index]
            let result: (Data, Double)? = autoreleasepool {
                guard let data = encode(image, type: .jpeg, quality: q) else { return nil }
                guard Double(data.count) < limit else { return (data, .infinity) }
                guard !Task.isCancelled, let decoded = MosaicRenderer.loadOrientedImage(from: data),
                      let back = RGBAPixels(decoded), let score = psnr(pixels, back) else { return nil }
                return (data, score)
            }
            guard let (data, score) = result else { break }
            if score >= target {
                if Double(data.count) < limit { chosen = (data, q) }
                lo = index + 1
            } else {
                hi = index - 1
            }
            index = (lo + hi) / 2
        }
        return chosen
    }

    /// PSNR over the RGB channels; ∞ is returned as 99.
    static func psnr(_ a: RGBAPixels, _ b: RGBAPixels) -> Double? {
        guard a.width == b.width, a.height == b.height else { return nil }
        var sum: Int = 0
        let n = a.data.count
        for i in 0..<n {
            let p = a.data[i], q = b.data[i]
            let dr = Int(p & 0xFF) - Int(q & 0xFF)
            let dg = Int((p >> 8) & 0xFF) - Int((q >> 8) & 0xFF)
            let db = Int((p >> 16) & 0xFF) - Int((q >> 16) & 0xFF)
            sum += dr * dr + dg * dg + db * db
        }
        let mse = Double(sum) / Double(n * 3)
        return mse == 0 ? 99 : 10 * log10(255 * 255 / mse)
    }

    // MARK: - Helpers

    static func encode(_ image: CGImage, type: UTType, quality: Double?) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
        var options: [CFString: Any] = [:]
        if let quality { options[kCGImageDestinationLossyCompressionQuality] = quality }
        CGImageDestinationAddImage(dest, image, options as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }

    static func resized(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }
}

/// An image as sRGB RGBA8 pixels, one UInt32 per pixel (R in the low byte).
struct RGBAPixels {
    let width: Int
    let height: Int
    let data: [UInt32]
    let isOpaque: Bool

    init?(_ image: CGImage) {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        self.width = width
        self.height = height
        var buffer = [UInt32](repeating: 0, count: width * height)
        let ok = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard ok else { return nil }
        // RGBA bytes already place red in the low byte of a native UInt32
        // on both supported architectures. Avoid rewriting every pixel.
        data = buffer
        isOpaque = !buffer.contains { $0 < 0xff00_0000 }
    }
}
