import CoreGraphics
import XCTest
@testable import MosaicCore

final class RestoreOriginalTests: XCTestCase {
    private func image(_ w: Int, _ h: Int) -> CGImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(gray: 0.6, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()!
    }

    func testLongScreenshotFitsWidthOnlyWhenUseful() {
        let viewport = CGSize(width: 848, height: 500)
        XCTAssertEqual(CanvasNavigationMath.readingScale(image: CGSize(width: 1000, height: 3200), viewport: viewport), 0.8)
        XCTAssertNil(CanvasNavigationMath.readingScale(image: CGSize(width: 600, height: 900), viewport: viewport))
        XCTAssertNil(CanvasNavigationMath.readingScale(image: CGSize(width: 100, height: 340), viewport: viewport))
    }

    @MainActor
    func testCancelRotatedCropDoesNotReopenAMovedFileOrChangeExportStatus() throws {
        let state = MosaicDocumentState()
        let source = image(287, 109)
        let missing = TestFiles.directory.appendingPathComponent(UUID().uuidString + ".png")
        state.loadImage(source, fileName: "moved.png", sourceURL: missing)
        state.commitStroke(MosaicStroke(tool: .pen, diameter: 5,
            points: [CGPoint(x: 40, y: 25)], color: .blue))
        state.commitStroke(MosaicStroke(tool: .arrow, diameter: 3,
            points: [.zero, CGPoint(x: 50, y: 15)], color: .sampled(0x439872)))
        state.undo()
        state.markCurrentExported()
        state.beginCrop()
        state.rotateClockwiseInCrop()
        XCTAssertEqual(state.strokes[0].color, .blue)
        XCTAssertEqual(state.redoStack[0].color, .sampled(0x439872))
        state.cancelCrop()
        XCTAssertTrue(state.originalImage === source)
        XCTAssertEqual(state.rotationQuarterTurns, 0)
        XCTAssertEqual(state.currentItem?.isExported, true)
        XCTAssertNil(state.errorMessage)

        state.beginCrop()
        state.rotateClockwiseInCrop()
        state.applyCrop()
        state.redo()
        XCTAssertEqual(state.strokes.map(\.color), [.blue, .sampled(0x439872)])
        XCTAssertEqual(state.currentItem?.isExported, false)
        state.restoreOriginal()
        XCTAssertEqual(state.originalImage?.width, 287)
        state.undo()
        XCTAssertEqual(state.originalImage?.height, 287)
        XCTAssertEqual(state.strokes.map(\.color), [.blue, .sampled(0x439872)])
        XCTAssertNil(state.errorMessage)
    }

    @MainActor
    func testCaptureWhileCroppingKeepsEditsOnTheirOwnImage() {
        let state = MosaicDocumentState()
        state.loadImage(image(400, 200), fileName: "first.png")
        state.commitStroke(MosaicStroke(tool: .rectangle, rect: CGRect(x: 10, y: 10, width: 50, height: 20)))
        state.beginCrop()
        state.rotateClockwiseInCrop()
        state.openCapturedImage(image(160, 300), fileName: "second.png")
        XCTAssertFalse(state.isCropping)
        state.cancelCrop()
        XCTAssertTrue(state.strokes.isEmpty)
        XCTAssertEqual(state.originalImage?.width, 160)
        state.selectPrevious()
        XCTAssertEqual(state.originalImage?.width, 400)
        XCTAssertEqual(state.strokes.count, 1)
        XCTAssertEqual(state.rotationQuarterTurns, 0)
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

        // Continue in edit order, including the crop made after the pen.
        state.undo()
        XCTAssertEqual(state.rotationQuarterTurns, 0)
        XCTAssertEqual(state.strokes.count, 2)
        state.undo()
        XCTAssertEqual(state.strokes.count, 1)
    }

    @MainActor
    func testCropUndoFollowsThePageAndNewMarksDropRedo() {
        let state = MosaicDocumentState()
        state.loadImage(image(120, 900), fileName: "first.png")
        let area = NormalizedCropRect(x: 0.1, y: 0.2, width: 0.8, height: 0.1)
        state.beginCrop()
        state.draftCropRect = area
        state.applyCrop()
        XCTAssertTrue(state.canUndo)
        state.openCapturedImage(image(150, 100), fileName: "second.png")
        XCTAssertFalse(state.canUndo)
        state.selectPrevious()
        state.undo()
        XCTAssertTrue(state.cropRect.isFull)
        XCTAssertTrue(state.canRedo)
        state.beginCrop()
        XCTAssertFalse(state.canRedo)
        state.applyCrop() // no change
        state.redo()
        XCTAssertEqual(state.currentItem?.cropRect, area)
        state.undo()
        state.commitStroke(MosaicStroke(tool: .pen, diameter: 3, points: [.zero], color: .red))
        XCTAssertFalse(state.canRedo)
        state.undo()
        XCTAssertFalse(state.canUndo)
    }

    @MainActor
    func testUndoInterleavesRotatedCropAndRedactionGroups() {
        let state = MosaicDocumentState()
        state.loadImage(image(400, 200), fileName: "marks.png")
        let mask = MosaicStroke(tool: .rectangle, diameter: 5,
                                rect: CGRect(x: 5, y: 11, width: 40, height: 20), group: 19)
        let pen = MosaicStroke(tool: .arrow, diameter: 1, points: [CGPoint(x: 17, y: 9)], group: 19, color: .red)
        state.commitStroke(mask)
        state.commitStroke(pen)
        state.beginCrop()
        state.rotateClockwiseInCrop()
        state.applyCrop()
        XCTAssertEqual(state.strokes[0].rect, CGRect(x: 11, y: 355, width: 20, height: 40))
        XCTAssertEqual(state.strokes[1].points, [CGPoint(x: 9, y: 383)])
        state.commitStroke(mask)
        state.beginCrop()
        state.rotateClockwiseInCrop()
        state.rotateClockwiseInCrop()
        state.applyCrop()
        let rotated = state.strokes
        state.undo()
        XCTAssertEqual(state.rotationQuarterTurns, 1)
        XCTAssertEqual(state.strokes.last, mask)
        state.undo()
        XCTAssertEqual(state.strokes.count, 2)
        state.undo()
        XCTAssertEqual(state.strokes, [mask, pen])
        XCTAssertEqual(state.originalImage?.width, 400)
        state.undo()
        XCTAssertFalse(state.canUndo)
        state.redo()
        XCTAssertEqual(state.strokes, [mask, pen])
        for _ in 0..<3 { state.redo() }
        XCTAssertEqual(state.strokes, rotated)
        XCTAssertEqual(state.rotationQuarterTurns, 3)
        XCTAssertFalse(state.canRedo)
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

    @MainActor
    func testRestoreIsPerItemAcrossEditsAndRemoval() {
        let state = MosaicDocumentState()
        state.loadImage(image(232, 92), fileName: "a.png")
        let a = MosaicStroke(tool: .rectangle, rect: CGRect(x: 8, y: 16, width: 96, height: 26))
        state.commitStroke(a)
        state.restoreOriginal()
        state.openCapturedImage(image(180, 500), fileName: "b.png")
        let b = MosaicStroke(tool: .pen, diameter: 3, points: [.zero], color: .red)
        state.commitStroke(b)
        state.restoreOriginal()
        state.selectPrevious()
        XCTAssertTrue(state.canUndo)
        state.undo()
        XCTAssertEqual(state.strokes, [a])
        state.removeItem(at: 0)
        XCTAssertTrue(state.canUndo)
        state.undo()
        XCTAssertEqual(state.strokes, [b])
    }

    @MainActor
    func testUndoRestorePreservesBothSidesOfCropHistory() {
        let state = MosaicDocumentState()
        state.loadImage(image(170, 726), fileName: "page.png")
        let area = NormalizedCropRect(x: 0.1, y: 0.15, width: 0.8, height: 0.7)
        state.beginCrop()
        state.draftCropRect = area
        state.applyCrop()
        state.beginCrop()
        state.rotateClockwiseInCrop()
        state.applyCrop()
        state.undo()
        XCTAssertTrue(state.canRedo)
        state.restoreOriginal()
        XCTAssertFalse(state.canRedo)
        state.undo()
        XCTAssertEqual(state.cropRect, area)
        XCTAssertTrue(state.canRedo)
        XCTAssertTrue(state.canUndo)
        state.undo()
        XCTAssertTrue(state.cropRect.isFull)
        state.redo()
        state.redo()
        XCTAssertEqual(state.rotationQuarterTurns, 1)
        XCTAssertEqual(state.originalImage?.height, 170)
        XCTAssertFalse(state.canRedo)
    }

    @MainActor
    func testNewMaskInvalidatesCompletedAndPendingTranslation() {
        let state = MosaicDocumentState()
        let original = image(300, 200)
        state.loadImage(original, fileName: "private.png")
        for ready in [false, true] {
            let id = state.beginTranslationPreview()
            if ready { state.updateTranslationPreview(original, id: id) }
            state.commitStroke(MosaicStroke(tool: .rectangle, rect: CGRect(x: 2, y: 2, width: 70, height: 15)))
            state.updateTranslationPreview(original, id: id)
            XCTAssertNil(state.displayedTranslation)
            XCTAssertNil(state.translationID)
            XCTAssertFalse(state.renderFinalImage() === original)
        }
    }
}
