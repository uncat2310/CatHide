import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import MosaicCore

final class ColorFidelityTests: XCTestCase {
    /// A Display P3 picture with a red that sRGB cannot show, written as PNG.
    private func p3PNG() throws -> Data {
        let p3 = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0, space: p3, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(colorSpace: p3, components: [1, 0, 0, 1])!)
        ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        let img = try XCTUnwrap(ctx.makeImage())
        return try XCTUnwrap(MosaicRenderer.encodeImage(img, format: .png, stripMetadata: true))
    }

    func testDisplayP3SurvivesLoadEditAndExport() throws {
        let loaded = try XCTUnwrap(MosaicRenderer.loadOrientedImage(from: try p3PNG()))
        XCTAssertEqual(loaded.colorSpace?.name, CGColorSpace.displayP3)
        let stroke = MosaicStroke(tool: .rectangle, rect: CGRect(x: 0, y: 0, width: 10, height: 10), effectStyle: .blur, granularity: .fine)
        let out = try XCTUnwrap(MosaicRenderer.renderFinalImage(original: loaded, strokes: [stroke], granularity: .medium, style: .blur))
        XCTAssertEqual(out.colorSpace?.name, CGColorSpace.displayP3)
        let data = try XCTUnwrap(MosaicRenderer.encodeImage(out, format: .png, stripMetadata: true))
        let back = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        XCTAssertEqual(back.colorSpace?.name, CGColorSpace.displayP3, "the exported file keeps its P3 profile")
    }

    func testJPEGPutsTransparencyOnWhite() throws {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 20, height: 20, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.clear(CGRect(x: 0, y: 0, width: 20, height: 20))
        let clear = try XCTUnwrap(ctx.makeImage())
        let data = try XCTUnwrap(MosaicRenderer.encodeImage(clear, format: .jpeg, stripMetadata: true))
        let back = try XCTUnwrap(MosaicRenderer.loadOrientedImage(from: data))
        let px = try XCTUnwrap(RGBAPixels(back))
        XCTAssertGreaterThan(px.data[0] & 0xFF, 240)
    }

    func testTransparentPNGKeepsAlpha() throws {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 20, height: 20, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.clear(CGRect(x: 0, y: 0, width: 20, height: 20))
        ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 10, height: 20))
        let png = try XCTUnwrap(MosaicRenderer.encodeImage(try XCTUnwrap(ctx.makeImage()), format: .png, stripMetadata: true))
        let loaded = try XCTUnwrap(MosaicRenderer.loadOrientedImage(from: png))
        let pen = MosaicStroke(tool: .pen, diameter: 2, points: [CGPoint(x: 2, y: 2), CGPoint(x: 5, y: 2)], color: .blue)
        let out = try XCTUnwrap(MosaicRenderer.renderFinalImage(original: loaded, strokes: [pen], granularity: .medium))
        let px = try XCTUnwrap(RGBAPixels(out))
        XCTAssertFalse(px.isOpaque, "the transparent half stays transparent")
    }
}
