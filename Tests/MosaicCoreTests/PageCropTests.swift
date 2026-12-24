import XCTest
@testable import MosaicCore

final class PageCropTests: XCTestCase {
    func testBothEndsCanCrossMultipleCutsWithoutResurrectingHiddenRows() {
        var t = Trim(width: 2310, height: 17994)
        t = t.removingRows(100..<500).removingRows(200..<250)
        XCTAssertEqual(t.bands, [0..<100,500..<600,650..<17994])
        let start = t.trimming(.top, by: 255, width: 2310, height: 17994)
        XCTAssertEqual(start.bands, [705..<17994])
        XCTAssertEqual(start.trimming(.top, by: -255, width: 2310, height: 17994), t)
        let end = t.trimming(.bottom, by: 100 - t.height, width: 2310, height: 17994)
        XCTAssertEqual(end.bands, [0..<100])
        XCTAssertEqual(end.trimming(.bottom, by: 99999, width: 2310, height: 17994), t)
        XCTAssertEqual(t.removingRows(-30..<20000), t)
        XCTAssertEqual(t.removingRows(95..<205).bands, [0..<95,655..<17994])
        XCTAssertEqual(t.trimming(.left, by: 5000, width: 2310, height: 17994).left, 2286)
    }

    func testTallAspectStaysAnchoredAndFourQuarterTurnsAreLossless() {
        let sizes: [(CGFloat, CGFloat)] = [(320,100000), (100000,320), (2310,17994), (1280,720)]
        for (w, h) in sizes {
            for r: CGFloat in [1,4.0/3,16.0/9,w/h] {
                let start = CanvasNavigationMath.fittedCropRect(within: .full, aspectRatio: r, imageWidth: w, imageHeight: h)
                var rotated = start
                for _ in 0..<4 { rotated = CanvasNavigationMath.rotateNormalizedCropClockwise(rotated) }
                XCTAssertEqual(rotated.width, start.width, accuracy: 1e-9)
                XCTAssertEqual(rotated.height, start.height, accuracy: 1e-9)
                for edge in [CropDragHandle.left, .right, .top, .bottom, .topLeft, .topRight, .bottomLeft, .bottomRight] {
                    for d: CGFloat in [-1.0, -0.04, 0, 0.3, 1] {
                        let rect = CanvasNavigationMath.adjustedCropRect(from: start, handle: edge,
                            deltaNormalized: CGSize(width: d, height: -d), aspectRatio: r,
                            imageWidth: w, imageHeight: h)
                        XCTAssertGreaterThanOrEqual(rect.x, 0)
                        XCTAssertGreaterThanOrEqual(rect.y, 0)
                        XCTAssertLessThanOrEqual(rect.x + rect.width, 1.000001)
                        XCTAssertLessThanOrEqual(rect.y + rect.height, 1.000001)
                        XCTAssertEqual(rect.width * w / (rect.height * h), r, accuracy: 1e-6)
                    }
                }
            }
        }
        let thin = CanvasNavigationMath.adjustedCropRect(from: .full, handle: .bottom,
            deltaNormalized: CGSize(width: 0, height: 0.9995), aspectRatio: nil, imageWidth: 1000, imageHeight: 100000)
        XCTAssertEqual(thin.pixelRect(width: 1000, height: 100000).height, 50)
        XCTAssertFalse(NormalizedCropRect(x: 0, y: 0, width: 1, height: 0.99999).isFull)
    }

    @MainActor func testStartEndAndScreenRespectBottomOrigin() {
        let state = MosaicDocumentState()
        state.isCropping = true
        state.draftCropRect = NormalizedCropRect(x: 0.2, y: 0, width: 0.6, height: 1)
        state.cropViewport = NormalizedCropRect(x: 0, y: 0.7, width: 1, height: 0.1)
        state.cropPage(.above)
        state.cropViewport = NormalizedCropRect(x: 0, y: 0.1, width: 1, height: 0.1)
        state.cropPage(.below)
        XCTAssertEqual(state.draftCropRect.cgImageCroppingRect(width: 1000, height: 10000),
                       CGRect(x: 200, y: 2000, width: 600, height: 7000))
        state.cropPage(.screen)
        XCTAssertEqual(state.draftCropRect, state.cropViewport)
    }
}
