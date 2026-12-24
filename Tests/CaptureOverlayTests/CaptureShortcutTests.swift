import AppKit
import MosaicCore
import SwiftUI
import XCTest
@testable import CatHide

/// Real AppKit key routing and strokes on a hidden panel. No desktop image,
/// global hotkey, clipboard or Screen Recording permission is needed.
@MainActor
private final class OverlayFixture {
    let panel: NSPanel
    let session: CaptureSession
    let view: CaptureOverlayView
    let start = CGPoint(x: 120, y: 180)
    let end = CGPoint(x: 820, y: 410)

    init(scale: Int = 1, finish: @escaping CaptureSession.Finish) throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.main else { throw XCTSkip("No display attached") }
        let frame = CGRect(x: 0, y: 0, width: 960, height: 560)
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 960 * scale, height: 560 * scale, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let frozen = FrozenScreen(screen: screen, image: try XCTUnwrap(bitmap.makeImage()), scale: CGFloat(scale), windows: [])
        session = CaptureSession(screens: [frozen], finish: finish)
        view = CaptureOverlayView(frozen: frozen, session: session)
        panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = view
        view.frame = frame
    }

    func press(_ text: String, _ code: UInt16) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: text,
            charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        XCTAssertTrue(view.performKeyEquivalent(with: event), text)
    }

    func mouse(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
            timestamp: 0, windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
    }

    func drag(_ a: CGPoint, _ b: CGPoint) throws {
        try view.mouseDown(with: mouse(.leftMouseDown, a))
        try view.mouseDragged(with: mouse(.leftMouseDragged, b))
        try view.mouseUp(with: mouse(.leftMouseUp, b))
    }

    var activeTool: MosaicTool? {
        view.subviews.compactMap { $0 as? NSHostingView<CaptureInkControls> }
            .first(where: { !$0.isHidden })?.rootView.tool
    }
}

final class CaptureShortcutTests: XCTestCase {
    @MainActor func testCaptureOwnsDrawingKeysBeforeAndDuringSelection() throws {
        let overlay = try OverlayFixture { _, _, _, _ in XCTFail("Unexpected capture") }
        defer { overlay.view.releaseImages() }

        let keys: [(String, UInt16)] = [("b", 11), ("v", 9), ("m", 46), ("x", 7), ("[", 33), ("]", 30)]
        for (text, code) in keys { try overlay.press(text, code) }
        XCTAssertNil(overlay.activeTool)
        try overlay.view.mouseDown(with: overlay.mouse(.leftMouseDown, overlay.start))
        try overlay.view.mouseDragged(with: overlay.mouse(.leftMouseDragged, overlay.end))
        for (text, code) in keys { try overlay.press(text, code) }
        try overlay.view.mouseUp(with: overlay.mouse(.leftMouseUp, overlay.end))
        XCTAssertNil(overlay.activeTool)
        for ((text, code), tool) in zip(keys, [MosaicTool.pen, .arrow, .mosaic, .eraser]) {
            try overlay.press(text, code)
            XCTAssertEqual(overlay.activeTool, tool)
        }
    }

    @MainActor func testPartialEraserAndMaskStayEditableAtBothScales() throws {
        for scale in [1, 2] {
            var strokes: [MosaicStroke] = []
            let overlay = try OverlayFixture(scale: scale) { image, marks, _, action in
                guard case .edit = action else { return XCTFail("Expected an editable capture") }
                XCTAssertEqual(image?.width, 700 * scale)
                XCTAssertEqual(image?.height, 230 * scale)
                strokes = marks
            }
            defer { overlay.view.releaseImages() }
            try overlay.drag(overlay.start, overlay.end)
            try overlay.press("b", 11)
            try overlay.drag(CGPoint(x: 200, y: 230), CGPoint(x: 740, y: 230))
            try overlay.press("m", 46)
            try overlay.drag(CGPoint(x: 200, y: 340), CGPoint(x: 740, y: 340))
            try overlay.press("x", 7)
            try overlay.drag(CGPoint(x: 480, y: 210), CGPoint(x: 480, y: 370))
            try overlay.press("e", 14)
            XCTAssertEqual(strokes.map(\.tool), [.pen, .mosaic, .eraser])
            let erasures = StrokeErasures(strokes, includeMosaic: true)
            for (i, y) in [50, 160].enumerated() {
                let stroke = try XCTUnwrap(erasures[i])
                XCTAssertTrue(stroke.contains(CGPoint(x: 125 * scale, y: y * scale)))
                XCTAssertFalse(stroke.contains(CGPoint(x: 360 * scale, y: y * scale)))
                XCTAssertTrue(stroke.contains(CGPoint(x: 550 * scale, y: y * scale)))
            }
        }
    }
}
