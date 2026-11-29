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

    func testInkStaysOnTopOfMaskingAndEraser() throws {
        let pen = MosaicStroke(tool: .pen, diameter: 8, points: [CGPoint(x: 50, y: 100), CGPoint(x: 350, y: 100)], color: .green)
        let mask = MosaicStroke(tool: .rectangle, rect: CGRect(x: 0, y: 0, width: 400, height: 300), effectStyle: .solid, granularity: .fine)
        let eraser = MosaicStroke(tool: .eraser, diameter: 60, points: [CGPoint(x: 200, y: 100)])
        let out = try XCTUnwrap(MosaicRenderer.renderFinalImage(original: grayImage(), strokes: [pen, mask, eraser], granularity: .medium))
        let g = pixel(out, 200, 100)
        XCTAssertGreaterThan(g.1, 150, "ink drawn before the mask still shows on top: \(g)")
        XCTAssertLessThan(g.0, 120)
        let masked = pixel(out, 100, 250)
        XCTAssertLessThan(masked.0, 40, "solid black mask elsewhere: \(masked)")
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
