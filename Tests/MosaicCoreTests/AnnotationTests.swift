import CoreGraphics
import XCTest
@testable import MosaicCore

final class AnnotationTests: XCTestCase {
    private func grayImage(_ w: Int = 400, _ h: Int = 300) -> CGImage {
        let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(CGColor(gray: 0.5, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()!
    }

    /// RGB at a point given bottom-left, as the strokes use.
    private func pixel(_ image: CGImage, _ x: Int, _ y: Int) -> (Int, Int, Int) {
        let px = RGBAPixels(image)!
        let v = px.data[(image.height - 1 - y) * px.width + x]
        return (Int(v & 0xFF), Int((v >> 8) & 0xFF), Int((v >> 16) & 0xFF))
    }

    func testPenAndArrowAreRendered() throws {
        let pen = MosaicStroke(tool: .pen, diameter: 6, points: [CGPoint(x: 20, y: 150), CGPoint(x: 180, y: 150)], color: .red)
        let arrow = MosaicStroke(tool: .arrow, diameter: 4, points: [CGPoint(x: 220, y: 40), CGPoint(x: 380, y: 260)], color: .blue)
        let out = try XCTUnwrap(MosaicRenderer.renderFinalImage(original: grayImage(), strokes: [pen, arrow], granularity: .medium))
        let r = pixel(out, 100, 150)
        XCTAssertGreaterThan(r.0, 200); XCTAssertLessThan(r.1, 120)
        let tip = pixel(out, 374, 250)
        XCTAssertGreaterThan(tip.2, 200, "arrow head should be blue: \(tip)")
        let untouched = pixel(out, 100, 50)
        XCTAssertEqual(untouched.0, untouched.2)
    }

    func testInkStaysAboveMaskButBothRespectALaterEraser() throws {
        let pen = MosaicStroke(tool: .pen, diameter: 8, points: [CGPoint(x: 50, y: 100), CGPoint(x: 350, y: 100)], color: .green)
        let mask = MosaicStroke(tool: .rectangle, rect: CGRect(x: 0, y: 0, width: 400, height: 300), effectStyle: .solid, granularity: .fine)
        let eraser = MosaicStroke(tool: .eraser, diameter: 60, points: [CGPoint(x: 200, y: 100)])
        let source = grayImage()
        let out = try XCTUnwrap(MosaicRenderer.renderFinalImage(original: source, strokes: [pen, mask, eraser], granularity: .medium))
        let hole = pixel(out, 200, 100)
        XCTAssertEqual(hole.0, hole.1)
        XCTAssertEqual(hole.1, hole.2)
        XCTAssertEqual(hole.0, pixel(source, 200, 100).0)
        let g = pixel(out, 120, 100)
        XCTAssertGreaterThan(g.1, 150, "ink drawn before the mask still shows on top: \(g)")
        XCTAssertLessThan(g.0, 120)
        let masked = pixel(out, 100, 250)
        XCTAssertLessThan(masked.0, 40, "solid black mask elsewhere: \(masked)")
    }

    func testFastEraserSwipePreservesBothEndsAndLaterInkAcrossTileBoundary() throws {
        let source = grayImage(1024, 144)
        let pen = MosaicStroke(tool: .pen, diameter: 7, points: [.init(x: 70, y: 72), .init(x: 980, y: 72)], color: .red)
        let eraser = MosaicStroke(tool: .eraser, diameter: 28, points: [.init(x: 512, y: 10), .init(x: 512, y: 120)])
        let after = MosaicStroke(tool: .pen, diameter: 5, points: [.init(x: 512, y: 72)], color: .blue)
        let out = try XCTUnwrap(MosaicRenderer.renderFinalImage(
            original: source, strokes: [pen, eraser, after], granularity: .fine))
        for x in [480, 540] { XCTAssertGreaterThan(pixel(out, x, 72).0, 200) }
        for x in [505, 519] { XCTAssertEqual(pixel(out, x, 72).0, pixel(source, x, 72).0) }
        XCTAssertGreaterThan(pixel(out, 512, 72).2, 200)

        let ctx = try XCTUnwrap(MosaicRenderer.makeSurfaceContext(drawing: source))
        let tiles = ImageTiles(original: source, strokes: [pen], style: .mosaic, granularity: .fine)
        let rect = CGRect(x: 0, y: 0, width: 1024, height: 144)
        XCTAssertTrue(tiles.draw(in: ctx, imageRect: rect, clip: rect, active: eraser))
        let preview = try XCTUnwrap(ctx.makeImage())
        XCTAssertEqual(pixel(preview, 512, 72).0, pixel(source, 512, 72).0)
        XCTAssertGreaterThan(pixel(preview, 538, 72).0, 200)
    }

    func testCurvedHeadAndMosaicCanBePartiallyWipedWithoutTouchingLaterStrokes() throws {
        let arrow = MosaicStroke(tool: .arrow, diameter: 8,
            points: [.init(x: 20, y: 50), .init(x: 130, y: 200), .init(x: 370, y: 200)])
        let mosaic = MosaicStroke(tool: .mosaic, diameter: 30,
            points: [.init(x: 20, y: 200), .init(x: 385, y: 200)])
        let wipe = MosaicStroke(tool: .eraser, diameter: 7, points: [.init(x: 357, y: 200)])
        let strokes = [arrow, mosaic, wipe, arrow]
        let cuts = StrokeErasures(strokes, includeMosaic: true)
        for i in [0, 1] {
            let outline = try XCTUnwrap(cuts[i])
            XCTAssertTrue(outline.contains(CGPoint(x: 344, y: 200)))
            XCTAssertFalse(outline.contains(CGPoint(x: 357, y: 200)))
        }
        XCTAssertNil(cuts[3])
        XCTAssertNil(StrokeErasures(strokes)[1], "Mask blending in the editor already accounts for erasers")
        var applied = cuts
        XCTAssertFalse(applied.apply(wipe, to: strokes[..<2], includeMosaic: true))
    }

    func testRectangularOverlayAndNonzeroSliceKeepOriginalIndices() throws {
        let rect = CGRect(x: 51.75, y: 508.5, width: 60.25, height: 25)
        let before = MosaicStroke(tool: .mosaic, rect: rect)
        let wipe = MosaicStroke(tool: .eraser, diameter: 6, points: [.init(x: 66, y: 512.5)])
        let marks = [before, before, wipe, before]
        var overlay = StrokeErasures()
        XCTAssertTrue(overlay.apply(wipe, to: marks[1..<2], includeMosaic: true))
        XCTAssertNil(overlay[0])
        XCTAssertFalse(try XCTUnwrap(overlay[1]).contains(wipe.points[0]))
        XCTAssertTrue(try XCTUnwrap(overlay[1]).contains(CGPoint(x: 96, y: 512)))
        let replay = StrokeErasures(marks, includeMosaic: true)
        XCTAssertEqual(replay[1], overlay[1])
        XCTAssertNil(replay[3])
        XCTAssertTrue(StrokeErasures(marks).isEmpty)
    }

    func testCachedBoundsContainInkAndMatchSequentialErasing() {
        var marks: [MosaicStroke] = []
        var incremental = StrokeErasures()
        for i in 0..<72 {
            let y = CGFloat(i * 507 % 1533) + 0.25
            let points = [CGPoint(x: 25.25, y: y), CGPoint(x: 155.5, y: y + 200), CGPoint(x: 300, y: y - 20)]
            let mark = MosaicStroke(tool: i.isMultiple(of: 2) ? .arrow : .pen, diameter: CGFloat(i % 8 + 1), points: points)
            XCTAssertTrue(mark.paintBounds.contains(StrokeErasures.outline(mark).boundingBoxOfPath))
            marks.append(mark)
            if i.isMultiple(of: 3) {
                let wipe = MosaicStroke(tool: .eraser, diameter: 10, points: [points[0]])
                incremental.apply(wipe, to: marks[...])
                marks.append(wipe)
            }
        }
        let replay = StrokeErasures(marks)
        for i in marks.indices { XCTAssertEqual(replay[i], incremental[i], "mark \(i)") }
    }

    func testErasingInsideOrAcrossADotAndRetracingTheSamePath() throws {
        let center = CGPoint(x: 124, y: 156)
        let dot = MosaicStroke(tool: .pen, diameter: 24, points: [center])
        let inside = MosaicStroke(tool: .eraser, diameter: 6, points: [center])
        let back = MosaicStroke(tool: .eraser, diameter: 6,
                                points: [.init(x: 80, y: 156), .init(x: 163, y: 156), .init(x: 80, y: 156)])
        let outside = MosaicStroke(tool: .eraser, diameter: 60, points: [center])
        for wipe in [inside, back, outside] {
            let result = StrokeErasures([dot, wipe])
            let shape = try XCTUnwrap(result[0])
            XCTAssertFalse(shape.contains(center))
            XCTAssertEqual(shape.contains(CGPoint(x: 124, y: 163)), wipe != outside)
        }
        let original = grayImage()
        let out = try XCTUnwrap(MosaicRenderer.renderFinalImage(
            original: original, strokes: [outside, dot], granularity: .fine))
        XCTAssertGreaterThan(pixel(out, 124, 156).0, 200)
    }

    func testInkWidthsScaleWithImage() {
        XCTAssertLessThan(InkWidth.thin.pixels(forImageWidth: 2000, height: 1000), InkWidth.medium.pixels(forImageWidth: 2000, height: 1000))
        XCTAssertLessThan(InkWidth.medium.pixels(forImageWidth: 2000, height: 1000), InkWidth.thick.pixels(forImageWidth: 2000, height: 1000))
        XCTAssertGreaterThanOrEqual(InkWidth.thin.pixels(forImageWidth: 100, height: 100), 2)
    }
}

final class DockLayoutTests: XCTestCase {
    /// Magnified tiles never overlap: each gap stays at least the resting spacing.
    func testNeighboursMoveAsideWithoutOverlap() {
        let size: CGFloat = 54, gap: CGFloat = 10, lead: CGFloat = 8
        for pointer in stride(from: CGFloat(0), through: 400, by: 7) {
            let t = CanvasNavigationMath.dockLayout(pointerX: pointer, count: 6, tileSize: size, spacing: gap, leadingPadding: lead, influenceRadius: 126, maxScale: 1.34, maxLift: 10)
            for i in 0..<5 {
                let c0 = lead + CGFloat(i) * (size + gap) + size / 2 + t[i].offsetX
                let c1 = lead + CGFloat(i + 1) * (size + gap) + size / 2 + t[i + 1].offsetX
                let edgeGap = (c1 - size * t[i + 1].scale / 2) - (c0 + size * t[i].scale / 2)
                XCTAssertGreaterThanOrEqual(edgeGap, gap - 0.01, "pointer \(pointer), tiles \(i)/\(i + 1)")
            }
        }
    }

    func testTileUnderPointerStaysPutAndRestIsIdentity() {
        let t = CanvasNavigationMath.dockLayout(pointerX: 8 + 64 * 2 + 27, count: 5, tileSize: 54, spacing: 10, leadingPadding: 8, influenceRadius: 126, maxScale: 1.34, maxLift: 10)
        XCTAssertEqual(t[2].offsetX, 0, accuracy: 0.01)
        XCTAssertLessThan(t[1].offsetX, 0); XCTAssertGreaterThan(t[3].offsetX, 0)
        XCTAssertEqual(CanvasNavigationMath.dockLayout(pointerX: nil, count: 3, tileSize: 54, spacing: 10, leadingPadding: 8, influenceRadius: 126, maxScale: 1.34, maxLift: 10), [.identity, .identity, .identity])
    }
}
