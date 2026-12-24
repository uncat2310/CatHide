import CoreGraphics
import XCTest
@testable import MosaicCore

final class ImageTileTests: XCTestCase {
    private func page(_ width: Int = 639, _ height: Int = 2141) throws -> CGImage {
        let context = try XCTUnwrap(MosaicRenderer.makeRGBAContext(width: width, height: height))
        let bytes = try XCTUnwrap(context.data?.assumingMemoryBound(to: UInt8.self))
        for y in 0..<height {
            let row = bytes + y * context.bytesPerRow
            for x in 0..<width {
                row[4*x] = UInt8(truncatingIfNeeded: x * 41)
                row[4*x+1] = UInt8(truncatingIfNeeded: y * 13)
                row[4*x+2] = UInt8(truncatingIfNeeded: x + y)
                row[4*x+3] = 255
            }
        }
        return try XCTUnwrap(context.makeImage())
    }

    private func compare(_ a: CGImage, _ b: CGImage, tolerance: Int = 0,
                         file: StaticString = #filePath, line: UInt = #line) throws {
        guard a.width == b.width, a.height == b.height else {
            return XCTFail("Dimension mismatch", file: file, line: line)
        }
        let left = try XCTUnwrap(MosaicRenderer.makeSurfaceContext(drawing: a))
        let right = try XCTUnwrap(MosaicRenderer.makeSurfaceContext(drawing: b))
        let l = try XCTUnwrap(left.data?.assumingMemoryBound(to: UInt8.self))
        let r = try XCTUnwrap(right.data?.assumingMemoryBound(to: UInt8.self))
        for y in 0..<a.height {
            let p = l + y * left.bytesPerRow, q = r + y * right.bytesPerRow
            if memcmp(p, q, 4 * a.width) == 0 { continue }
            for x in 0..<(a.width * 4) where abs(Int(p[x]) - Int(q[x])) > tolerance {
                return XCTFail("Pixel \(x/4),\(y) channel \(x%4) \(p[x]) vs \(q[x])", file: file, line: line)
            }
        }
    }

    func testMosaicGridStartsAtTopLeftEvenWhenLastBlockIsPartial() throws {
        let image = try page(97, 83)
        for size in [10, 11, 22] {
            let result = try XCTUnwrap(MosaicRenderer.makeMosaicImage(from: image, blockSize: CGFloat(size)))
            let context = try XCTUnwrap(MosaicRenderer.makeSurfaceContext(drawing: result))
            let data = try XCTUnwrap(context.data?.assumingMemoryBound(to: UInt32.self))
            func pixel(_ x: Int, _ y: Int) -> UInt32 { data[y * context.bytesPerRow / 4 + x] }
            for y in 0..<83 {
                for x in 0..<97 {
                    XCTAssertEqual(pixel(x, y), pixel(x - x % size, y - y % size))
                }
            }
            XCTAssertNotEqual(pixel(0, 0), pixel(0, size))
            XCTAssertNotEqual(pixel(0, 0), pixel(size, 0))
        }
    }

    func testMaskReferenceSideMatchesWindowsAtLongPageThreshold() {
        let level = MosaicGranularity.medium
        for (w, h) in [(1400, 648), (648, 1400)] {
            XCTAssertEqual(level.blockSize(forPixelDimensions: w, height: h), 22)
            XCTAssertEqual(level.blurRadius(forPixelDimensions: w, height: h), 18)
        }
        XCTAssertEqual(level.blockSize(forPixelDimensions: 800, height: 2000), 31)
        for (w, h) in [(800, 2001), (2001, 800), (800, 22000)] {
            XCTAssertEqual(level.blockSize(forPixelDimensions: w, height: h), 12)
            XCTAssertEqual(level.blurRadius(forPixelDimensions: w, height: h), 10)
        }
    }

    func testTileSeamsWithMasksInkEraseAndCrop() throws {
        let image = try page()
        let crop = NormalizedCropRect(x: 0.12, y: 0.04, width: 0.81, height: 0.88)
        for style in [MosaicEffectStyle.solid, .mosaic, .blur] {
            let strokes: [MosaicStroke] = [
                .init(tool: .rectangle, rect: CGRect(x: 425, y: 210, width: 135, height: 1422), effectStyle: style),
                .init(tool: .mosaic, diameter: 24, points: [CGPoint(x: 68, y: 490), CGPoint(x: 546, y: 550)]),
                .init(tool: .eraser, diameter: 30, points: [CGPoint(x: 512, y: 1024)]),
                .init(tool: .pen, diameter: 16, points: [CGPoint(x: 140, y: 460), CGPoint(x: 573, y: 1323)]),
                .init(tool: .arrow, diameter: 8, points: [CGPoint(x: 392, y: 1248), CGPoint(x: 522, y: 1544)])
            ]
            let tiled = ImageTiles(original: image, strokes: strokes, style: style, granularity: .medium)
            let output = try XCTUnwrap(tiled.export(crop: crop))
            let reference = try XCTUnwrap(MosaicRenderer.makeSurfaceContext(drawing: image))
            let complete = MosaicRenderer.renderStrokes(
                strokes, onto: reference, width: image.width, height: image.height, scale: 1,
                original: image, fallbackStyle: style, fallbackGranularity: .medium
            ) { spec in
                MosaicRenderer.makeEffectImage(from: image, style: spec.style, granularity: spec.granularity,
                                                originalWidth: image.width, originalHeight: image.height)
            }
            XCTAssertTrue(complete)
            let expected = MosaicRenderer.cropImage(try XCTUnwrap(reference.makeImage()), normalizedCrop: crop)
            // Core Graphics antialiases a diagonal brush at slightly different
            // subpixel coordinates in the translated mask. Bound that error.
            try compare(output, expected, tolerance: 3)
            let inside = CGRect(x: 352, y: 480, width: 127, height: 240)
            try compare(XCTUnwrap(output.cropping(to: inside)), XCTUnwrap(expected.cropping(to: inside)),
                        tolerance: style == .blur ? 2 : 0)
        }
    }

    func testOpaqueRedactionHasNoClearSeamsAtFractionalZoom() throws {
        let original = try page()
        let entire = CGRect(x: 0, y: 0, width: original.width, height: original.height)
        let tiles = ImageTiles(original: original, strokes: [.init(tool: .rectangle, rect: entire)],
                               style: .solid, granularity: .fine)
        for zoom in [0.38, 0.733, 1.125] {
            let context = try XCTUnwrap(MosaicRenderer.makeRGBAContext(width: 910, height: 1205))
            let display = CGRect(x: 5.3, y: -19.2, width: entire.width * zoom, height: entire.height * zoom)
            let clip = display.intersection(CGRect(x: 0, y: 0, width: 910, height: 1205))
            context.interpolationQuality = .high
            XCTAssertTrue(tiles.draw(in: context, imageRect: display, clip: clip))
            let bytes = try XCTUnwrap(context.data?.assumingMemoryBound(to: UInt8.self))
            for y in 1..<Int(clip.maxY - 1) {
                let row = bytes + context.bytesPerRow * (context.height - 1 - y)
                for x in Int(ceil(clip.minX)) + 1..<Int(clip.maxX - 1) {
                    if row[4*x+3] != 255 || row[4*x] > 26 {
                        return XCTFail("Mask seam at \(x), \(y) with zoom \(zoom)")
                    }
                }
            }
        }
    }

    func testMissingEffectIsNotSilentlySkipped() throws {
        let source = try page(32, 32)
        let context = try XCTUnwrap(MosaicRenderer.makeSurfaceContext(drawing: source))
        XCTAssertFalse(MosaicRenderer.renderStrokes(
            [.init(tool: .rectangle, rect: CGRect(x: 0, y: 0, width: 32, height: 32))],
            onto: context, width: 32, height: 32, scale: 1, original: source, fallbackStyle: .blur,
            fallbackGranularity: .medium, effectImageProvider: { _ in nil }))
    }

    func testViewportOriginalAndActiveMaskAtPageEnd() throws {
        let image = try page(601, 10000)
        let rect = CGRect(x: 0, y: 0, width: 601, height: 10000)
        let clip = CGRect(x: 0, y: 0, width: 601, height: 556)
        let ctx = try XCTUnwrap(MosaicRenderer.makeRGBAContext(width: 601, height: 556))
        let pending = MosaicStroke(tool: .mosaic, diameter: 97, points: [CGPoint(x: 512, y: 512)])
        let tiles = ImageTiles(original: image, strokes: [], style: .solid, granularity: .fine)
        let applied = ImageTiles(original: image, strokes: [pending], style: .solid, granularity: .fine)
        XCTAssertTrue(tiles.draw(in: ctx, imageRect: rect, clip: clip, active: pending))
        let result = try XCTUnwrap(ctx.makeImage())
        let area = NormalizedCropRect(x: 0, y: 0, width: 1, height: 0.0556)
        try compare(result, XCTUnwrap(applied.export(crop: area)))
        XCTAssertTrue(applied.draw(in: ctx, imageRect: rect, clip: clip, original: true))
        try compare(XCTUnwrap(ctx.makeImage()), MosaicRenderer.cropImage(image, normalizedCrop: area))
    }

    func testReadingSelectionAndZoomAnchors() throws {
        let image = CGSize(width: 2236, height: 3520)
        let viewport = CGSize(width: 1166, height: 660)
        XCTAssertNil(CanvasNavigationMath.readingScale(image: image, viewport: viewport))
        XCTAssertEqual(CanvasNavigationMath.readingScale(image: image, viewport: viewport, isScrollCapture: true), 0.5)
        XCTAssertNil(CanvasNavigationMath.readingScale(image: CGSize(width: 2236, height: 850),
                                                       viewport: viewport, isScrollCapture: true))
        for (start, end) in [(-564.0, -1444.0), (125.0, 250.0), (574.0, 1444.0)] {
            let offset = CanvasNavigationMath.zoomOffset(CGSize(width: 0, height: start),
                oldScale: 0.5, newScale: 1, image: image, viewport: viewport)
            XCTAssertEqual(offset.height, end)
        }
        let wheel = CanvasNavigationMath.classifyScrollWheel(deltaX: 0, deltaY: -2, hasPreciseDeltas: false,
            isTrackpadGesture: false, isCommandPressed: false, reading: true)
        XCTAssertEqual(wheel, .pan(delta: CGSize(width: 0, height: 72)))
    }
}
