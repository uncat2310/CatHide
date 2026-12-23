import CoreGraphics
import Darwin

/// A scrolling capture is append-only. Reserve address space once, commit
/// physical pages as rows arrive, and give those same pages to the final image.
public final class ScrollBuffer {
    public let width: Int
    public let maxHeight: Int
    public private(set) var height = 0
    private let stride: Int
    private let space = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let format = CGImageAlphaInfo.premultipliedLast.rawValue
    private var buffer: UnsafeMutableRawPointer?

    public init?(width: Int) {
        guard (1...134_217_728).contains(width) else { return nil }
        self.width = width
        stride = (width * 4 + 63) & ~63
        maxHeight = min(100_000, 134_217_728 / width)
        guard let p = mmap(nil, stride * maxHeight, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0),
              p != MAP_FAILED else { return nil }
        buffer = p
    }

    deinit {
        if let buffer { munmap(buffer, stride * maxHeight) }
    }

    public func append(_ frame: CGImage, rows: Range<Int>) -> Bool {
        guard let buffer, frame.width == width, rows.lowerBound >= 0, rows.upperBound <= frame.height,
              rows.count <= maxHeight - height else { return false }
        if rows.isEmpty { return true }
        let rect = CGRect(x: 0, y: rows.lowerBound, width: width, height: rows.count)
        guard let portion = rows.count == frame.height ? frame : frame.cropping(to: rect),
              let context = CGContext(data: buffer + height * stride, width: width, height: rows.count,
                                      bitsPerComponent: 8, bytesPerRow: stride, space: space, bitmapInfo: Self.format)
        else { return false }
        context.setBlendMode(.copy)
        context.draw(portion, in: CGRect(origin: .zero, size: rect.size))
        height += rows.count
        return true
    }

    public func finish() -> CGImage? {
        let bytes = height * stride
        guard let base = buffer, bytes > 0,
              let provider = CGDataProvider(dataInfo: nil, data: base, size: bytes, releaseData: { _, address, length in
                  munmap(UnsafeMutableRawPointer(mutating: address), length)
              }) else { return nil }
        buffer = nil
        let pageSize = Int(getpagesize())
        let unused = (bytes + pageSize - 1) & ~(pageSize - 1)
        if unused < stride * maxHeight { munmap(base + unused, stride * maxHeight - unused) }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: stride, space: space, bitmapInfo: CGBitmapInfo(rawValue: Self.format),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
