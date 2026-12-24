import AppKit
import CoreGraphics
import XCTest
@testable import MosaicCore

final class SmartCompressorTests: XCTestCase {
    private func makeImage(width: Int, height: Int, draw: (CGContext) -> Void) -> CGImage {
        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        draw(ctx)
        return ctx.makeImage()!
    }

    /// A fake app window: flat panels and antialiased text.
    private func screenshotLike() -> CGImage {
        makeImage(width: 1200, height: 800) { ctx in
            ctx.setFillColor(CGColor(red: 0.96, green: 0.96, blue: 0.97, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 1200, height: 800))
            ctx.setFillColor(CGColor(red: 0.2, green: 0.45, blue: 0.9, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 740, width: 1200, height: 60))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            for row in 0..<20 {
                ("项目周报 Weekly report \(row) — 电话 13800138000" as NSString).draw(
                    at: NSPoint(x: 40, y: 700 - row * 32),
                    withAttributes: [.font: NSFont.systemFont(ofSize: 15)]
                )
            }
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    /// Smooth gradients with noise, like a photo.
    private func photoLike() -> CGImage {
        let w = 900, h = 600
        var pixels = [UInt8](repeating: 255, count: w * h * 4)
        var seed: UInt32 = 12345
        for y in 0..<h {
            for x in 0..<w {
                seed = seed &* 1_103_515_245 &+ 12345
                let noise = Double((seed >> 16) & 0x1F) - 16
                let i = (y * w + x) * 4
                pixels[i] = UInt8(clamping: Int(120 + 100 * sin(Double(x) / 70) + noise))
                pixels[i + 1] = UInt8(clamping: Int(110 + 80 * cos(Double(y) / 50) + noise))
                pixels[i + 2] = UInt8(clamping: Int(Double(x + y) / 6 + noise))
            }
        }
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        return CGImage(
            width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
    }

    func testScreenshotStaysLossless() throws {
        let result = try XCTUnwrap(SmartCompressor.compress(screenshotLike()))
        XCTAssertEqual(result.content, .graphic)
        XCTAssertNotEqual(result.format.fileExtension, "jpg", "\(result.format)")
        XCTAssertLessThanOrEqual(result.bytes, result.originalBytes)
    }

    func testPhotoBecomesSmallerJPEG() throws {
        let result = try XCTUnwrap(SmartCompressor.compress(photoLike()))
        XCTAssertEqual(result.content, .photo)
        guard case .jpeg = result.format else { return XCTFail("\(result.format)") }
        XCTAssertTrue(result.format.title.contains("有损"))
        XCTAssertLessThan(result.bytes, result.originalBytes / 2)
        let back = try XCTUnwrap(MosaicRenderer.loadOrientedImage(from: result.data))
        XCTAssertEqual(back.width, 900)
    }

    func testFewColoursUsePalette() throws {
        let image = makeImage(width: 400, height: 300) { ctx in
            for i in 0..<12 {
                ctx.setFillColor(CGColor(red: CGFloat(i) / 12, green: 0.5, blue: 1 - CGFloat(i) / 12, alpha: 1))
                ctx.fill(CGRect(x: i * 33, y: 0, width: 33, height: 300))
            }
        }
        let result = try XCTUnwrap(SmartCompressor.compress(image))
        guard case .pngPalette(let n) = result.format else { return XCTFail("\(result.format)") }
        XCTAssertLessThanOrEqual(n, 13)
        // Lossless: decoding gives back the same pixels.
        let back = try XCTUnwrap(MosaicRenderer.loadOrientedImage(from: result.data))
        let a = try XCTUnwrap(RGBAPixels(image)), b = try XCTUnwrap(RGBAPixels(back))
        XCTAssertEqual(a.data, b.data)
    }

    func testSinglePixelSideRetainsBothDimensionsWithRememberedHalfSize() throws {
        for (width, height) in [(1, 17), (19, 1), (1, 1)] {
            let image = makeImage(width: width, height: height) { _ in }
            let result = try XCTUnwrap(SmartCompressor.compress(image, halveSize: true))
            XCTAssertEqual(result.width, width)
            XCTAssertEqual(result.height, height)
            XCTAssertEqual(result.format.fileExtension, "png")
        }
    }

    func testHalveSize() throws {
        let result = try XCTUnwrap(SmartCompressor.compress(screenshotLike(), halveSize: true))
        XCTAssertEqual(result.width, 600)
        XCTAssertEqual(result.height, 400)
        XCTAssertLessThan(result.bytes, result.originalBytes)
    }
}
