import AppKit
import CryptoKit
import ImageIO
import KeyboardShortcuts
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
    @MainActor func testAutomaticMaskSymbolKeepsTilesAndSparkleAtToolbarSizes() throws {
        for points: CGFloat in [16, 18] {
            for scale: CGFloat in [1, 2] {
                let renderer = ImageRenderer(content: Feature.redact.icon.image(size: points).foregroundStyle(.white))
                renderer.scale = scale
                let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
                XCTAssertEqual(rep.pixelsWide, Int(points * scale))
                XCTAssertEqual(rep.pixelsHigh, rep.pixelsWide)
                let unit = points * scale / 24
                func alpha(_ x: CGFloat, _ y: CGFloat) -> CGFloat {
                    rep.colorAt(x: Int(x * unit), y: Int(y * unit))?.alphaComponent ?? 0
                }
                for row in 0..<3 {
                    for col in 0...row {
                        XCTAssertGreaterThan(alpha(4 + 7 * CGFloat(col), 5 + 7 * CGFloat(row)), 0.8)
                    }
                }
                XCTAssertGreaterThan(alpha(18, 7), 0.8)
                XCTAssertLessThan(alpha(8, 19), 0.25)
            }
        }
    }

    @MainActor func testBackspaceClearsGlobalShortcutWithoutAVisibleDeleteButton() throws {
        _ = NSApplication.shared
        var updates: [KeyboardShortcuts.Shortcut?] = []
        let field = KeyboardShortcuts.RecorderCocoa(shortcut: .init(.f1)) { updates.append($0) }
        let cell = GlobalShortcutField.KeyCell(textCell: field.stringValue)
        field.cell = cell
        XCTAssertTrue(cell.cancelButtonRect(forBounds: field.bounds).isEmpty)
        XCTAssertFalse(field.stringValue.isEmpty)
        // The recorder uses performClick for the Backspace/Delete event.
        try XCTUnwrap(cell.cancelButtonCell).performClick(field)
        XCTAssertEqual(updates, [nil])
        XCTAssertTrue(field.stringValue.isEmpty)
        cell.cancelButtonCell?.performClick(field)
        XCTAssertEqual(updates, [nil])
    }

    func testNewTranslationDefaultPreservesSavedChoices() throws {
        let domain = "CatHide.SelectionTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        XCTAssertEqual(TranslationService.Provider.preferred(in: defaults), .index)
        XCTAssertFalse(TranslationService(vision: true).sendsImage)
        for provider in TranslationService.Provider.allCases {
            defaults.set(provider.rawValue, forKey: "translate.provider")
            XCTAssertEqual(TranslationService.Provider.preferred(in: defaults), provider)
        }
    }

    func testSelectionPreservesParagraphsAndIgnoresEmptyValues() {
        XCTAssertNil(SelectionReader.usable(nil))
        XCTAssertNil(SelectionReader.usable(" \n\t\u{00A0}"))
        let sample = "👋 North East\nNew York 与 Canada"
        XCTAssertEqual(SelectionReader.usable(sample), sample)
    }

    func testOnlyUnansweredIndexBatchRetriesOnce() async throws {
        let index = TranslationService(provider: .index)
        var calls = 0
        let translated = try await index.withGatewayRetry {
            calls += 1
            if calls == 1 { throw TranslationService.GatewayTimeout.noResponse }
            return "结果"
        }
        XCTAssertEqual(translated, "结果")
        XCTAssertEqual(calls, 2)
        for provider in [TranslationService.Provider.index, .custom] {
            calls = 0
            do {
                _ = try await TranslationService(provider: provider).withGatewayRetry {
                    calls += 1
                    throw TranslationService.GatewayTimeout.noResponse
                }
                XCTFail("Expected a timeout")
            } catch let error as URLError { XCTAssertEqual(error.code, .timedOut) }
            XCTAssertEqual(calls, provider == .index ? 2 : 1)
        }
        calls = 0
        do {
            _ = try await index.withGatewayRetry {
                calls += 1
                throw URLError(.networkConnectionLost)
            }
            XCTFail("A broken stream must not be replayed")
        } catch let error as URLError { XCTAssertEqual(error.code, .networkConnectionLost) }
        XCTAssertEqual(calls, 1)
    }

    func testIndexModelScopeAndPrivacy() throws {
        XCTAssertEqual(TranslationService().indexModel, .fast)
        let models = TranslationService.IndexModel.allCases
        XCTAssertEqual(Set(models.compactMap { $0.cacheKey("同一段文字") }).count, 3)
        for model in models {
            let service = TranslationService(provider: .index, model: "private", vision: true, thinking: true, indexModel: model)
            let body = try service.chatBody("Hello", images: [], stream: true)
            XCTAssertEqual(body["model"] as? String, "Index-Translate-" + model.rawValue)
            XCTAssertEqual(body["stream"] as? Bool, true)
            XCTAssertEqual((body["chat_template_kwargs"] as? [String: Bool])?["enable_thinking"], false)
            XCTAssertNil(body["enable_thinking"])
            XCTAssertThrowsError(try service.chatBody("Hello", images: [Data([1, 2])], stream: true))
            XCTAssertNil(model.cacheKey(String(repeating: "a", count: 16_385)))
        }
        let custom = TranslationService(provider: .custom, model: "private", indexModel: .large)
        let body = try custom.chatBody("Hello", images: [], stream: true)
        XCTAssertEqual(body["model"] as? String, "private")
        XCTAssertNil(body["chat_template_kwargs"])
    }

    func testIndexRepairsAmbiguousRowsTogetherAndKeepsNumericLabelsLocal() async throws {
        let service = TranslationService()
        let lines = ["red", "green", "blue", "yellow", "white", "black"]
        var calls = 0
        let result = try await service.resolve("[5] 白\n[2] 绿\n[3] A\n[3] B", for: lines) { missing in
            calls += 1
            XCTAssertEqual(missing, ["red", "blue", "yellow", "black"])
            return "[4] 黑\n[1] 红\n[3] 黄\n[2] 蓝"
        }
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(result, ["红", "绿", "蓝", "黄", "白", "黑"])
        let plan = TranslationPlan(["12:30", "Platform 12", "$15", "→", "駅"], keepNumbersLocal: true)
        let translated = try await plan.translate { input, _ in
            XCTAssertEqual(input, ["Platform 12", "駅"])
            return ["12 号站台", "车站"]
        }
        XCTAssertEqual(translated, ["12:30", "12 号站台", "$15", "→", "车站"])
        let dates = TranslationPlan(["1/12", "09:40"], keepNumbersLocal: true)
        XCTAssertTrue(dates.batches.isEmpty)
    }

    func testIndexRepairNeverFillsFromTheWrongNumberOrReplaysPaidRequests() async {
        let lines = ["a", "b", "c", "d", "e"]
        for (provider, reply, expected) in [(TranslationService.Provider.index, "[1] 甲", 1),
                                            (.index, "未编号", 0), (.custom, "[0] 甲", 0)] {
            var calls = 0
            do {
                _ = try await TranslationService(provider: provider).resolve(reply, for: lines) { _ in
                    calls += 1
                    return "[1] 二\n[1] 错位\n[2] 三\n[4] 五"
                }
                XCTFail("Missing lines must prevent export")
            } catch { XCTAssertEqual(calls, expected) }
        }
    }

    @MainActor func testOnlyRecentCompleteTranslationsAreReused() async {
        let cache = RecentTranslations()
        func key(_ text: String) -> RecentTranslations.Key { SHA256.hash(data: Data(text.utf8)) }
        let a = key("zh\n[1] cat\n[2] dog")
        await cache.store(["猫", ""], for: a)
        let partial = await cache.lookup(a)
        XCTAssertNil(partial)
        await cache.store(["猫", "狗"], for: a)
        let hit = await cache.lookup(a)
        let wrongTarget = await cache.lookup(key("ja\n[1] cat\n[2] dog"))
        let reordered = await cache.lookup(key("zh\n[1] dog\n[2] cat"))
        let expired = await cache.lookup(a, now: .now + .seconds(46))
        XCTAssertEqual(hit, ["猫", "狗"])
        XCTAssertNil(wrongTarget)
        XCTAssertNil(reordered)
        XCTAssertNil(expired)
        for i in 0..<4 { await cache.store(["条目"], for: key("row \(i)")) }
        let evicted = await cache.lookup(a)
        XCTAssertNil(evicted)
        await cache.store([String(repeating: "x", count: 16_385)], for: a)
        let oversized = await cache.lookup(a)
        XCTAssertNil(oversized)
    }

    @MainActor func testScreenshotPNGKeepsEveryPixelAtBothDisplayScales() throws {
        let w = 257, h = 89
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let pixels = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
            bytesPerRow: w * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let input = try XCTUnwrap(pixels.data).assumingMemoryBound(to: UInt8.self)
        for i in 0..<(w * h) {
            input[i * 4] = UInt8(truncatingIfNeeded: i)
            input[i * 4 + 1] = UInt8(truncatingIfNeeded: i * 47)
            input[i * 4 + 2] = UInt8(truncatingIfNeeded: i >> 3)
            input[i * 4 + 3] = 255
        }
        let image = try XCTUnwrap(pixels.makeImage())
        for scale: CGFloat in [1, 2] {
            let png = try XCTUnwrap(ScreenshotOutput.pngData(image, scale: scale))
            let source = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
            let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual(decoded.width, w)
            XCTAssertEqual(decoded.height, h)
            let output = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                bytesPerRow: w * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            output.draw(decoded, in: CGRect(x: 0, y: 0, width: w, height: h))
            XCTAssertEqual(memcmp(input, try XCTUnwrap(output.data), w * h * 4), 0)
        }
    }

    @MainActor func testPaletteCanHideSampleAndReturnWithoutClosingTheSelection() throws {
        let overlay = try OverlayFixture { _, _, _, _ in XCTFail("Unexpected capture") }
        defer { overlay.view.releaseImages() }
        try overlay.drag(overlay.start, overlay.end)
        try overlay.press("c", 8)
        let panel = try XCTUnwrap(overlay.view.subviews.compactMap { $0 as? NSHostingView<PaletteView> }.first)
        let hide = try XCTUnwrap(panel.rootView.pick)
        hide()
        XCTAssertTrue(panel.isHidden)
        try overlay.view.mouseDown(with: overlay.mouse(.leftMouseDown, CGPoint(x: 415, y: 315)))
        XCTAssertFalse(panel.isHidden)
        XCTAssertNil(try XCTUnwrap(panel.rootView.model.colors.first).percent)
        let esc = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: overlay.panel.windowNumber, context: nil,
            characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 53))
        hide()
        overlay.view.keyDown(with: esc)
        XCTAssertFalse(panel.isHidden)
        overlay.view.keyDown(with: esc)
        XCTAssertNil(panel.superview)
        try overlay.press("b", 11)
        XCTAssertEqual(overlay.activeTool, .pen)
    }

    @MainActor func testFloatingToolsStayReachableAfterResize() {
        let room = CGSize(width: 680, height: 400)
        XCTAssertEqual(ImageToolPanel.position(.zero, width: 300, height: 290, in: room), CGPoint(x: 380, y: 0))
        XCTAssertEqual(ImageToolPanel.position(CGSize(width: -900, height: 700),
                                              width: 300, height: 290, in: room), CGPoint(x: 0, y: 110))
        XCTAssertEqual(ImageToolPanel.position(CGSize(width: -900, height: 700),
                                              width: 800, height: 590, in: room), .zero)
    }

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
