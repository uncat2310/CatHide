import AppKit
import MosaicCore
import XCTest
@testable import CatHide

@MainActor
private final class PointerWindow: NSWindow {
    var testPointer = CGPoint.zero
    override var mouseLocationOutsideOfEventStream: NSPoint { testPointer }
    override var isKeyWindow: Bool { true }
}

final class CanvasPointerTests: XCTestCase {
    @MainActor
    func testTitlebarAndBottomControlsDontDrawOverZoomedImage() throws {
        _ = NSApplication.shared
        let window = PointerWindow(contentRect: NSRect(x: 10, y: 20, width: 940, height: 560),
                                   styleMask: [.titled, .resizable, .fullSizeContentView],
                                   backing: .buffered, defer: false)
        window.titleVisibility = .hidden
        window.toolbarStyle = .unified
        window.toolbar = NSToolbar(identifier: "CanvasPointerTests")
        let originalCursor = NSCursor.current
        defer { originalCursor.set() }
        let state = MosaicDocumentState()
        let view = CanvasInteractiveView(state: state)
        window.contentView = view
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 1100, height: 780, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        state.openCapturedImage(try XCTUnwrap(bitmap.makeImage()), fileName: "test.png")
        state.zoomMode = .custom(2)
        window.layoutIfNeeded()
        view.syncStateIfNeeded()
        view.updateTrackingAreas()

        func event(_ point: CGPoint, _ type: NSEvent.EventType = .mouseMoved) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1,
                clickCount: 1, pressure: 1))
        }

        let content = window.contentLayoutRect
        let frame = view.convert(view.bounds, to: nil)
        XCTAssertGreaterThan(frame.maxY, content.maxY)
        let center = CGPoint(x: content.midX, y: content.midY)
        for tool in [MosaicTool.mosaic, .eraser, .pen, .arrow] {
            state.tool = tool
            view.syncStateIfNeeded()
            for x in [frame.minX + 75, frame.midX, frame.maxX - 75] {
                view.mouseMoved(with: try event(center))
                XCTAssertEqual(NSCursor.current, .crosshair)
                let toolbar = CGPoint(x: x, y: (frame.maxY + content.maxY) / 2)
                view.mouseMoved(with: try event(toolbar))
                view.cursorUpdate(with: try event(toolbar))
                XCTAssertEqual(NSCursor.current, .arrow)
                view.mouseDown(with: try event(toolbar, .leftMouseDown))
                view.mouseUp(with: try event(toolbar, .leftMouseUp))
                XCTAssertTrue(state.strokes.isEmpty)
            }
            view.mouseEntered(with: try event(center))
            XCTAssertEqual(NSCursor.current, .crosshair)
            state.isPointerOverFloatingControls = true
            view.syncStateIfNeeded()
            XCTAssertEqual(NSCursor.current, .arrow)
            window.testPointer = center
            view.mouseMoved(with: try event(center))
            state.isPointerOverFloatingControls = false
            view.syncStateIfNeeded()
            XCTAssertEqual(NSCursor.current, .crosshair, "Restore on the first move away from a control")
        }
    }
}
