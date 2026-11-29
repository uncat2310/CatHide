import CoreGraphics
import XCTest
@testable import MosaicCore

final class RestoreOriginalTests: XCTestCase {
    private func image(_ w: Int, _ h: Int) -> CGImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(gray: 0.6, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()!
    }

    @MainActor
    func testRestoreRemovesEverythingAndUndoBringsItBack() throws {
        let state = MosaicDocumentState()
        state.loadImage(image(400, 200), fileName: "a.png")
        XCTAssertFalse(state.canRestore)

        state.commitStroke(MosaicStroke(tool: .rectangle, rect: CGRect(x: 10, y: 10, width: 50, height: 20)))
        state.commitStroke(MosaicStroke(tool: .pen, diameter: 4, points: [CGPoint(x: 1, y: 1), CGPoint(x: 90, y: 90)], color: .red))
        state.beginCrop()
        state.rotateClockwiseInCrop()
        state.applyCrop()
        XCTAssertEqual(state.originalImage?.width, 200, "turned a quarter")
        XCTAssertTrue(state.canRestore)

        state.restoreOriginal()
        XCTAssertTrue(state.strokes.isEmpty)
        XCTAssertEqual(state.rotationQuarterTurns, 0)
        XCTAssertTrue(state.cropRect.isFull)
        XCTAssertEqual(state.originalImage?.width, 400, "back the right way round")
        XCTAssertTrue(state.canUndo)

        state.undo()
        XCTAssertEqual(state.strokes.count, 2)
        XCTAssertEqual(state.rotationQuarterTurns, 1)
        XCTAssertEqual(state.originalImage?.width, 200)

        // A normal undo afterwards takes back the last stroke as usual.
        state.undo()
        XCTAssertEqual(state.strokes.count, 1)
    }

    @MainActor
    func testNewStrokeAfterRestoreDropsTheSnapshot() {
        let state = MosaicDocumentState()
        state.loadImage(image(300, 300), fileName: "b.png")
        state.commitStroke(MosaicStroke(tool: .rectangle, rect: CGRect(x: 0, y: 0, width: 10, height: 10)))
        state.restoreOriginal()
        state.commitStroke(MosaicStroke(tool: .rectangle, rect: CGRect(x: 50, y: 50, width: 10, height: 10)))
        state.undo()
        XCTAssertTrue(state.strokes.isEmpty)
        XCTAssertFalse(state.canUndo, "the old edits do not come back after new work")
    }
}
