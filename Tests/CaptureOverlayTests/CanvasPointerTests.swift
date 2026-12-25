import AppKit
import MosaicCore
import SwiftUI
import XCTest
@testable import CatHide

@MainActor
private final class PointerWindow: NSWindow {
    var testPointer = CGPoint.zero
    override var mouseLocationOutsideOfEventStream: NSPoint { testPointer }
    var key = true
    override var isKeyWindow: Bool { key }
}

final class CanvasPointerTests: XCTestCase {
    @MainActor
    func testLongCaptureCanTakeKeysWhenItsEditorBecomesKeyLater() async throws {
        _ = NSApplication.shared
        let window = PointerWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 640),
                                   styleMask: .titled, backing: .buffered, defer: false)
        window.key = false
        let state = MosaicDocumentState()
        let image = try XCTUnwrap(MosaicRenderer.makeMaskContext(width: 320, height: 2_400)?.makeImage())
        state.openCapturedImage(image, fileName: "long.png", isScrollCapture: true)
        let view = CanvasInteractiveView(state: state)
        let host = try XCTUnwrap(window.contentView)
        view.frame = host.bounds
        host.addSubview(view)
        view.syncStateIfNeeded()
        func flushFocus() async {
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        }
        // Opening from the nonactivating preview can finish before the app becomes active.
        // AppKit can then transfer the keys without a second didBecomeKey notification.
        await flushFocus()
        XCTAssertFalse(window.isKeyWindow)
        window.key = true
        XCTAssertTrue(window.firstResponder === view)

        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 30))
        host.addSubview(text)
        XCTAssertTrue(window.makeFirstResponder(text))
        state.beginCrop()
        view.syncStateIfNeeded()
        await flushFocus()
        XCTAssertTrue(window.firstResponder === text)

        window.makeFirstResponder(nil)
        state.isEditingBrushSize = true
        state.cancelCrop()
        view.syncStateIfNeeded()
        await flushFocus()
        XCTAssertFalse(window.firstResponder === view)
    }

    @MainActor
    func testCapturePreviewCanTakeKeysWithoutActivatingTheApp() {
        _ = NSApplication.shared
        let preview = capturePreview("长截图", content: EmptyView())
        XCTAssertTrue(preview.canBecomeKey)
        XCTAssertTrue(preview.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(preview.becomesKeyOnlyIfNeeded)
        XCTAssertTrue(preview.styleMask.contains([.resizable, .closable, .miniaturizable]))
        XCTAssertEqual(preview.level, .normal)
    }

    @MainActor
    func testInterruptionDropsOnlyTheLiveGestureOnEveryTool() throws {
        _ = NSApplication.shared
        let window = PointerWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
                                   styleMask: .titled, backing: .buffered, defer: false)
        let state = MosaicDocumentState()
        let view = CanvasInteractiveView(state: state)
        window.contentView = view
        let image = try XCTUnwrap(MosaicRenderer.makeMaskContext(width: 920, height: 760)?.makeImage())
        state.openCapturedImage(image, fileName: "one.png")
        let cursor = NSCursor.current
        defer { cursor.set() }
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            let point = CGPoint(x: type == .leftMouseDown ? 350 : 590, y: type == .leftMouseDown ? 280 : 400)
            return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false, keyCode: 53))
        for tool in [MosaicTool.pen, .arrow, .mosaic, .rectangle, .eraser] {
            state.tool = tool
            view.syncStateIfNeeded()
            let before = state.strokes.count
            for action in 0..<3 {
                view.mouseDown(with: try event(.leftMouseDown))
                view.mouseDragged(with: try event(.leftMouseDragged))
                if action == 0 { view.keyDown(with: escape) }
                if action == 1 { NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window) }
                view.mouseUp(with: try event(.leftMouseUp))
                XCTAssertEqual(state.strokes.count, before + (action == 2 ? 1 : 0), "\(tool), \(action)")
            }
        }
        state.tool = .rectangle
        view.syncStateIfNeeded()
        let drawn = try XCTUnwrap(state.strokes.first { $0.tool == .rectangle }?.rect)
        let count = state.strokes.count
        view.mouseDown(with: try event(.leftMouseDown))
        view.mouseUp(with: try event(.leftMouseUp))
        XCTAssertEqual(state.strokes.count, count + 1)
        XCTAssertEqual(state.strokes.last?.rect, drawn)
        state.tool = .pen
        view.syncStateIfNeeded()
        view.mouseDown(with: try event(.leftMouseDown))
        state.openCapturedImage(image, fileName: "same pixels, different item.png")
        view.mouseUp(with: try event(.leftMouseUp))
        XCTAssertTrue(state.strokes.isEmpty)
    }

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
