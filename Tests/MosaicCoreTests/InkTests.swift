import CoreGraphics
import XCTest
@testable import MosaicCore

final class InkTests: XCTestCase {
    private let bounds = CGRect(x: 0, y: 0, width: 400, height: 300)
    private let start = CGPoint(x: 50, y: 150)
    private let tip = CGPoint(x: 350, y: 150)

    @MainActor func testWidthsAreIndependentBoundedAndPersistent() throws {
        let suite = "catHide.ink.test.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ink = InkSettings(defaults: defaults)
        XCTAssertEqual(InkSettings.presets, [1, 2, 3, 5, 8])
        XCTAssertEqual(ink.pixels(for: .pen), 3)
        XCTAssertEqual(ink.pixels(for: .arrow), 2)
        XCTAssertFalse(ink.curved)
        ink.setPixels(0, for: .arrow)
        ink.setPixels(1000, for: .pen)
        ink.curved = true
        let saved = InkSettings(defaults: defaults)
        XCTAssertEqual(saved.pixels(for: .arrow, imageWidth: 4000, height: 3000), 1)
        XCTAssertEqual(saved.pixels(for: .pen, imageWidth: 400, height: 18000), 32)
        XCTAssertTrue(saved.curved)
        for px in InkSettings.range {
            saved.setPixels(px, for: .pen)
            XCTAssertEqual(saved.pixels(for: .pen), px)
            XCTAssertEqual(saved.pixels(for: .arrow), 1)
        }
    }

    @MainActor func testEraserHasItsOwnPixelRangeAndDoesNotMoveOtherTools() throws {
        let suite = "catHide.eraser.test.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = InkSettings(defaults: defaults)
        XCTAssertEqual(settings.pixels(for: .eraser), 16)
        XCTAssertEqual(settings.pixels(for: .mosaic), 32)
        XCTAssertEqual(InkSettings.maskPresets, [8, 16, 32, 64, 96])
        settings.setPixels(78, for: .mosaic)
        settings.quickEffect = .solid
        let again = InkSettings(defaults: defaults)
        XCTAssertEqual(again.pixels(for: .mosaic), 78)
        XCTAssertEqual(again.quickEffect, .solid)
        XCTAssertEqual(InkSettings.eraserPresets, [4, 8, 16, 32, 64])
        settings.setPixels(-1, for: .eraser)
        XCTAssertEqual(settings.pixels(for: .eraser), 1)
        settings.setPixels(140, for: .eraser)
        XCTAssertEqual(InkSettings(defaults: defaults).pixels(for: .eraser), 120)
        XCTAssertEqual(settings.pixels(for: .arrow), 2)
        XCTAssertEqual(settings.pixels(for: .pen), 3)
        settings.setPixels(6, for: .pen)
        XCTAssertEqual(settings.pixels(for: .eraser), 120)
    }

    @MainActor func testLegacyWidthRemainsUntilFirstExplicitChoice() throws {
        let suite = "catHide.ink.legacy.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("medium", forKey: "catHide.inkWidth")
        let ink = InkSettings(defaults: defaults)
        XCTAssertEqual(ink.pixels(for: .arrow, imageWidth: 2200, height: 1600), 10)
        ink.setPixels(2, for: .arrow)
        XCTAssertEqual(ink.pixels(for: .arrow, imageWidth: 2200, height: 1600), 2)
        XCTAssertEqual(ink.pixels(for: .pen, imageWidth: 2200, height: 1600), 10)
    }

    func testCurveFollowsDragAndKeepsTip() {
        var straight = ArrowGesture(start: start, curved: false)
        _ = straight.points(to: CGPoint(x: 210, y: 230), inside: bounds)
        XCTAssertEqual(straight.points(to: tip, inside: bounds), [start, tip])
        for direction: CGFloat in [-1, 1] {
            var sample = ArrowGesture(start: start, curved: true)
            _ = sample.points(to: CGPoint(x: 200, y: 150 + 80 * direction), inside: bounds)
            let curve = sample.points(to: tip, inside: bounds)
            XCTAssertEqual(curve.first, start)
            XCTAssertEqual(curve.last, tip)
            XCTAssertEqual(curve.count, 3)
            XCTAssertGreaterThan((curve[1].y - start.y) * direction, 40)
            let arrow = MosaicRenderer.arrowPaths(from: start, to: tip, width: 2, control: curve[1])
            let end = arrow.shaft.currentPoint
            XCTAssertEqual((tip.x - end.x) * (tip.y - curve[1].y), (tip.y - end.y) * (tip.x - curve[1].x), accuracy: 0.0001)
            XCTAssertTrue(arrow.head.boundingBoxOfPath.insetBy(dx: -0.01, dy: -0.01).contains(tip))
        }
    }

    func testCurveStaysInsideCropAndIgnoresSamplingRate() {
        let edge = CGPoint(x: 0, y: 299)
        var click = ArrowGesture(start: edge, curved: true)
        XCTAssertEqual(click.points(to: edge, inside: bounds), [edge, edge])
        let points = click.points(to: CGPoint(x: 200, y: 299), inside: bounds)
        XCTAssertTrue(bounds.contains(points[1]))
        XCTAssertLessThan(points[1].y, 290)
        var coarse = ArrowGesture(start: start, curved: true)
        var fine = coarse
        _ = coarse.points(to: CGPoint(x: 150, y: 200), inside: bounds)
        for i in 1...100 {
            let p = CGPoint(x: 50 + CGFloat(i), y: 150 + CGFloat(i) / 2)
            _ = fine.points(to: p, inside: bounds)
        }
        XCTAssertEqual(coarse.points(to: tip, inside: bounds)[1].y, fine.points(to: tip, inside: bounds)[1].y, accuracy: 0.001)
    }

    func testFineHeadsScaleAndShortArrowKeepsShaft() {
        for width in InkSettings.presets {
            let paths = MosaicRenderer.arrowPaths(from: start, to: tip, width: CGFloat(width))
            XCTAssertEqual(paths.head.boundingBoxOfPath.width, CGFloat(width) * 5, accuracy: 0.001)
        }
        let short = MosaicRenderer.arrowPaths(from: .zero, to: CGPoint(x: 10, y: 0), width: 8)
        XCTAssertGreaterThan(short.shaft.currentPoint.x, 3)
        XCTAssertLessThan(short.width, 3)
        XCTAssertEqual(short.head.boundingBoxOfPath.maxX, 10, accuracy: 0.001)
    }

    func testGentleBendHasNoSuddenDirectionChange() {
        // A one-pixel move near the automatic bend must not flip the whole arrow.
        var previous: CGFloat?
        for y in 150...210 {
            var drag = ArrowGesture(start: start, curved: true)
            _ = drag.points(to: CGPoint(x: 200, y: CGFloat(y)), inside: bounds)
            let point = drag.points(to: tip, inside: bounds)[1]
            if let previous { XCTAssertLessThan(abs(point.y - previous), 8) }
            previous = point.y
        }
    }

    func testCurvedInkIsNotFlattenedToAChordOnExport() throws {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(bounds)
        let image = try XCTUnwrap(ctx.makeImage())
        let stroke = MosaicStroke(tool: .arrow, diameter: 3, points: [start, CGPoint(x: 180, y: 270), tip], color: .red)
        let out = try XCTUnwrap(MosaicRenderer.renderFinalImage(original: image, strokes: [stroke], granularity: .fine))
        let pixels = try XCTUnwrap(RGBAPixels(out))
        func marked(_ x: Int, _ y: Int) -> Bool { ((pixels.data[(299 - y) * 400 + x] >> 8) & 255) < 190 }
        XCTAssertTrue((208...216).contains { marked(185, $0) })
        XCTAssertFalse(marked(185, 150))
        XCTAssertTrue((148...154).contains { marked(347, $0) })
    }
}
