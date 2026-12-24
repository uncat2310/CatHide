import AppKit
import ImageIO
import MosaicCore
import XCTest
@testable import CatHide

final class VisionTranslationTests: XCTestCase {
    private var deepSeek: TranslationService {
        TranslationService(provider: .custom, base: "https://api.deepseek.com", model: "deepseek-flash", vision: true)
    }

    func testFullChatEndpointAlsoAcceptsModelsWithoutDuplicatingPath() throws {
        var cfg = deepSeek
        cfg.base = " https://example.org/endpoint/v1/chat/completions/ "
        XCTAssertEqual(try cfg.endpoint("models").absoluteString, "https://example.org/endpoint/v1/models")
        XCTAssertEqual(try cfg.endpoint("chat/completions").absoluteString, "https://example.org/endpoint/v1/chat/completions")
        for invalid in ["http://example.org/v1", "https://example.org/v1?key=abc", "https://user:pass@example.org"] {
            cfg.base = invalid
            XCTAssertThrowsError(try cfg.endpoint("models"))
        }
    }

    func testOnlyOptedInProviderReceivesPNG() throws {
        let picture = try TranslationService.probeImage("803247")
        let images = try deepSeek.visionImages(picture)
        XCTAssertEqual(images.count, 1)
        let body = try deepSeek.chatBody("仅返回图中数字", images: images, stream: true)
        XCTAssertEqual(body["thinking"] as? [String: String], ["type": "disabled"])
        XCTAssertEqual(body["stream"] as? Bool, true)
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        let parts = try XCTUnwrap(messages.first?["content"] as? [[String: Any]])
        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual(parts[1]["text"] as? String, "仅返回图中数字")
        XCTAssertEqual((parts[0]["image_url"] as? [String: String])?["url"], "data:image/png;base64," + images[0].base64EncodedString())
        for provider in TranslationService.Provider.allCases {
            var disabled = deepSeek
            disabled.provider = provider
            disabled.vision = provider != .custom
            XCTAssertThrowsError(try disabled.chatBody("测试", images: images, stream: true))
        }
        var enabled = deepSeek
        enabled.thinking = true
        let on = try enabled.chatBody("test", images: [], stream: true)
        XCTAssertEqual(on["thinking"] as? [String: String], ["type": "enabled"])
    }

    func testLongUploadClipsOnceAndCoversBothEnds() throws {
        let source = try XCTUnwrap(Raster.make(96, 7800) { ctx in
            ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 3900, width: 96, height: 3900))
            ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 96, height: 3900))
        })
        let images = try deepSeek.visionImages(source).map { data in
            let decoder = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
            return try XCTUnwrap(CGImageSourceCreateImageAtIndex(decoder, 0, nil))
        }
        XCTAssertEqual(images.count, 4)
        XCTAssertGreaterThan(images.reduce(0) { $0 + $1.height }, source.height)
        XCTAssertEqual(Palette.samples(images[0]).first?.hex, "#FF0000")
        XCTAssertEqual(Palette.samples(images[3]).first?.hex, "#0000FF")
        XCTAssertEqual(source.height, 7800)
    }

    func testVisionMatchingPreservesDifferentLabelsAndRepeatedRows() {
        let reply = """
        ["Activity","活动"]
        ["Readme","说明"]
        ["5 stars","5 颗星"]
        ["Readme","说明二"]
        ["Shipping volume 512","运输量 512"]
        ["not done yet",
        """
        let blocks = ["Readme", "License", "5 stars", "Readme", "Activity", "Shipping volume 513"]
            .map { TranslationBlock(text: $0, rect: .zero) }
        let result = VisionTranslation(reply, complete: false)
        XCTAssertEqual(result.pairs.count, 5)
        XCTAssertEqual(result.aligned(to: blocks), ["说明", nil, "5 颗星", "说明二", "活动", nil])
    }

    @MainActor func testSampleUsesActualPixelsAndRestoresPanel() throws {
        let image = try XCTUnwrap(Raster.make(1024, 512) { ctx in
            for x in stride(from: 0, to: 1024, by: 4) {
                ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
                ctx.fill(CGRect(x: x, y: 0, width: 1, height: 512))
                ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
                ctx.fill(CGRect(x: x + 1, y: 0, width: 3, height: 512))
            }
        })
        let model = PaletteSelection(image)
        XCTAssertEqual(model.colors.map(\.hex), ["#0000FF", "#FF0000"])
        XCTAssertEqual(try XCTUnwrap(model.colors.first?.percent), 75, accuracy: 1)
        model.picking = true
        model.sample(x: 0, y: 0.25)
        XCTAssertFalse(model.picking)
        XCTAssertEqual(model.colors.first?.hex, "#FF0000")
        XCTAssertEqual(model.colors.first?.share, "取样")
        model.sample(x: 1, y: 1)
        XCTAssertEqual(model.colors.first?.hex, "#0000FF")
        XCTAssertEqual(model.colors.count, 3)
        XCTAssertEqual(model.index, 0)
        model.move(.right)
        XCTAssertEqual(model.colors[0].string(model.mode), "rgb(0, 0, 255)")
    }

    func testTransparentBackgroundDoesNotCountAsBlack() throws {
        let image = try XCTUnwrap(Raster.make(4, 1) { ctx in
            ctx.clear(CGRect(x: 0, y: 0, width: 4, height: 1))
            ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
            ctx.fill(CGRect(x: 1, y: 0, width: 1, height: 1))
            ctx.setFillColor(CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1.0 / 3))
            ctx.fill(CGRect(x: 2, y: 0, width: 1, height: 1))
        })
        let colors = Palette.samples(image)
        XCTAssertEqual(colors.map(\.hex), ["#FF0000", "#00FF00"])
        XCTAssertEqual(colors.first?.share, "75%")
    }
}
