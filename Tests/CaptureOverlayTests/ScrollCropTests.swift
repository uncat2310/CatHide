import CoreGraphics
import MosaicCore
import XCTest
@testable import CatHide

final class ScrollCropTests: XCTestCase {
    func testSmallEditorCropReleasesOriginalBufferAndPreservesPixels() throws {
        let w = 2048, h = 1408
        weak var backing: NSMutableData?
        let crop = try autoreleasepool {
            let data = try XCTUnwrap(NSMutableData(length: w * h * 4))
            backing = data
            let pixels = data.mutableBytes.assumingMemoryBound(to: UInt32.self)
            for y in 32..<96 {
                for x in 9..<137 { pixels[y * w + x] = 0xff000000 | UInt32(y << 8 | x) }
            }
            let provider = try XCTUnwrap(CGDataProvider(dataInfo: Unmanaged.passRetained(data).toOpaque(),
                data: data.bytes, size: data.length, releaseData: { info, _, _ in
                    Unmanaged<NSMutableData>.fromOpaque(info!).release()
                }))
            let image = try XCTUnwrap(CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
            var trim = Trim(width: w, height: h)
            XCTAssertTrue(Raster.trim(image, trim, forEditor: true) === image)
            trim.left = 9
            trim.right = 137
            trim.top = 32
            trim.bottom = 96
            return try XCTUnwrap(Raster.trim(image, trim, forEditor: true))
        }
        XCTAssertNil(backing)
        XCTAssertEqual(crop.width, 128)
        XCTAssertEqual(crop.height, 64)
        let ctx = try XCTUnwrap(MosaicRenderer.makeSurfaceContext(drawing: crop))
        let pixels = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt32.self)
        for y in 0..<crop.height {
            for x in 0..<crop.width {
                XCTAssertEqual(pixels[y * ctx.bytesPerRow / 4 + x], 0xff000000 | UInt32((y + 32) << 8 | (x + 9)))
            }
        }
    }

    func testCutBandsMatchBetweenPreviewExportAndEditor() throws {
        let image = try XCTUnwrap(Raster.make(52, 120) { context in
            for row in 0..<120 {
                context.setFillColor(red: CGFloat(row) / 120, green: 0.3, blue: 0.2, alpha: 1)
                context.fill(CGRect(x: 0, y: row, width: 52, height: 1))
            }
        })
        var trim = Trim(width: 52, height: 120)
        trim.left = 2
        trim.top = 10
        trim.cuts = [28..<45, 80..<90]
        let export = try XCTUnwrap(Raster.trim(image, trim))
        let editor = try XCTUnwrap(Raster.trim(image, trim, forEditor: true))
        XCTAssertEqual(editor.width, 50)
        XCTAssertEqual(editor.height, 83)
        XCTAssertEqual(try XCTUnwrap(export.dataProvider?.data) as Data, try XCTUnwrap(editor.dataProvider?.data) as Data)
    }
}
