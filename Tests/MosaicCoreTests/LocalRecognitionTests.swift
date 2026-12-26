import AppKit
@testable import MosaicCore
import XCTest

final class LocalRecognitionTests: XCTestCase {
    func testToolbarLabelsLeaveMenuIconsAndDropdownsAlone() throws {
        func labels(_ text: String, _ positions: [Int?]) -> [RecognizedPage.Line] {
            let boxes = positions.map { x in x.map { CGRect(x: $0, y: 0, width: 8, height: 20) } }
            return RecognizedPage.translationLabels(OCRRun(text: text,
                frame: OCRBox(CGRect(x: 0, y: 0, width: 136, height: 20)),
                score: 1, confidence: [], glyphs: boxes))
        }
        let menu = labels("  Edit  View  ", [nil,nil,20,28,36,44,nil,nil,84,92,100,108,nil,nil])
        XCTAssertEqual(menu.map(\.text), ["Edit", "View"])
        XCTAssertGreaterThan(menu[0].rect.minX, 16)
        XCTAssertLessThan(menu[0].rect.maxX, 57)
        XCTAssertGreaterThan(menu[1].rect.minX, 80)
        XCTAssertLessThan(menu[1].rect.maxX, 121)
        let one = try XCTUnwrap(labels("① Theme ✓", [8,nil,32,40,48,56,64,nil,90]).first)
        XCTAssertEqual(one.text, "Theme")
        XCTAssertGreaterThan(one.rect.minX, 22)
        XCTAssertLessThan(one.rect.maxX, 86)
        XCTAssertEqual(labels("New  York", [4,12,20,nil,nil,38,46,54,62]).map(\.text), ["New  York"])
        XCTAssertEqual(labels("5 stars", [5,nil,22,30,38,46,54]).first?.text, "5 stars")
        let language = try XCTUnwrap(labels("文A English", [1,9,nil,24,32,40,48,56,64,72]).first)
        XCTAssertLessThan(language.rect.maxX, 84)
    }

    func testBatchAndSerialRecognitionPreserveRowOrderGlyphsAndConfidence() throws {
        let engine = try LocalOCR()
        let image = makeTextImage([
            "Gate 23", "Boarding starts at the north entrance in five minutes", "서울역",
            "Ticket price 135.80", "東京駅", "Arrivals", "请前往三号站台", "Airport", "Exit 9"
        ], width: 1120, lineHeight: 64)
        let serial = try engine.recognize(image, batchSize: 1)
        let batch = try engine.recognize(image)
        XCTAssertGreaterThan(serial.count, 5)
        XCTAssertEqual(batch.map(\.text), serial.map(\.text))
        for (a, b) in zip(batch, serial) {
            XCTAssertEqual(a.rect, b.rect)
            XCTAssertEqual(a.glyphs, b.glyphs)
            XCTAssertEqual(a.score, b.score, accuracy: 0.0001)
            XCTAssertEqual(a.confidence, b.confidence)
        }
    }

    func testSectionUnderlinesDoNotCollapseIndependentRows() throws {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 640, height: 400, bitsPerComponent: 8,
                                        bytesPerRow: 640, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 640, height: 400))
        ctx.setFillColor(gray: 0, alpha: 1)
        for y in [66, 219] { ctx.fill(CGRect(x: 10, y: 400 - y, width: 620, height: 2)) }
        let ys = [25, 85, 122, 180, 235, 272, 360]
        let lines: [OCRRun] = ys.enumerated().flatMap { i, y in
            (0..<(i == 6 ? 1 : 2)).map { col in
                OCRRun(text: "R\(i)C\(col)", frame: OCRBox(CGRect(x: 25 + col * 315, y: y, width: 128, height: 24)),
                       score: 1, confidence: [], glyphs: [])
            }
        }
        let result = OCRTable(image: try XCTUnwrap(ctx.makeImage()), lines: lines)
        XCTAssertEqual(result.rows, (0..<6).map { ["R\($0)C0", "R\($0)C1"] } + [["R6C0", ""]])
        XCTAssertEqual(result.rowFrames.count, 7)
        // A vertical rule is evidence of real grid cells, including multiline values.
        ctx.fill(CGRect(x: 310, y: 0, width: 2, height: 400))
        let grid = OCRTable(image: try XCTUnwrap(ctx.makeImage()), lines: lines)
        XCTAssertEqual(grid.rows.count, 3)
        XCTAssertEqual(grid.rows.dropFirst().first, ["R1C0 R2C0 R3C0", "R1C1 R2C1 R3C1"])
    }

    func testTextAndTableOnTheSamePixels() throws {
        let image = makeTextImage(["商品             库存             价格", "苹果              12               8.50", "茶叶              31              19.00"],
                                  width: 600, lineHeight: 58)
        let text = try RecognizedPage.local(image, job: .translation)
        XCTAssertTrue(text.lines.contains { $0.text.contains("苹果") })
        XCTAssertTrue(text.rows.isEmpty)
        let result = try RecognizedPage.local(image, job: .reading)
        XCTAssertEqual(result.rows, [["商品", "库存", "价格"], ["苹果", "12", "8.50"], ["茶叶", "31", "19.00"]])
    }

    func testTilingIsBoundedAndComplete() {
        for (w, h) in [(1, 100_000), (100_000, 1), (3200, 8200), (1920, 1080)] {
            let rects = SensitiveDetector.tiles(width: CGFloat(w), height: CGFloat(h))
            XCTAssertLessThan(rects.count, 200)
            XCTAssertEqual(rects.reduce(CGRect.null) { $0.union($1) }, CGRect(x: 0, y: 0, width: w, height: h))
            XCTAssertTrue(rects.allSatisfy { $0.width <= 2400 && $0.height <= 2400 && !$0.isEmpty })
        }
    }

    func testTileSeamsPreferWholeTextAndKeepRepeatedRowsAndColumns() throws {
        // Top strip ends at y = 760 (Quartz). The first reading clips the row.
        let image = try XCTUnwrap(MosaicRenderer.makeRGBAContext(width: 640, height: 2200)?.makeImage())
        let small = CGRect(x: 12, y: 760, width: 114, height: 8)
        let full = CGRect(x: 12, y: 740, width: 124, height: 28)
        let next = full.offsetBy(dx: 0, dy: 32)
        let other = full.offsetBy(dx: 220, dy: 0)
        for job in [OCRJob.translation, .reading] {
            var count = 0
            let page = try RecognizedPage.scan(image, job: job) { _, _ in
                defer { count += 1 }
                var local = RecognizedPage()
                if count == 0 {
                    local.lines = [.init(text: "Cli", rect: small.offsetBy(dx: 0, dy: -760)),
                                   .init(text: "Click", rect: next.offsetBy(dx: 0, dy: -760))]
                } else {
                    local.lines = [full, other, next].map { .init(text: "Click", rect: $0) }
                }
                return local
            }
            XCTAssertEqual(count, 2)
            XCTAssertEqual(page.lines.map(\.text), ["Click", "Click", "Click"])
            XCTAssertEqual(page.lines.map(\.rect), [next, full, other])
        }
    }

    func testHorizontalTileSeamKeepsSingleAndBetterReading() throws {
        let image = try XCTUnwrap(MosaicRenderer.makeRGBAContext(width: 2200, height: 640)?.makeImage())
        var n = 0
        let page = try RecognizedPage.scan(image, job: .translation) { _, _ in
            defer { n += 1 }
            var local = RecognizedPage()
            local.lines = n == 0 ? [
                .init(text: "Station", rect: CGRect(x: 1360, y: 40, width: 80, height: 20)),
                .init(text: "Unique", rect: CGRect(x: 1320, y: 9, width: 120, height: 18))
            ] : [.init(text: "Station 22", rect: CGRect(x: 600, y: 40, width: 114, height: 20))]
            return local
        }
        XCTAssertEqual(page.lines.map(\.text), ["Station 22", "Unique"])
        XCTAssertEqual(page.lines.first?.rect.width, 114)
    }

    func testMalformedTilesFailWithoutReturningPartialResults() throws {
        for height in [128, 4000] {
            let image = try XCTUnwrap(MosaicRenderer.makeRGBAContext(width: 320, height: height)?.makeImage())
            for bad in [CGRect.null, .infinite, CGRect(x: 10, y: 60_000, width: 1, height: 30)] {
                XCTAssertThrowsError(try RecognizedPage.scan(image, job: .privacy) { _, _ in
                    var part = RecognizedPage()
                    part.masks = [.init(id: 0, kind: .phone, text: "phone", rect: bad)]
                    return part
                })
                XCTAssertThrowsError(try RecognizedPage.scan(image, job: .translation) { _, _ in
                    var part = RecognizedPage()
                    part.lines = [.init(text: "line", rect: bad)]
                    return part
                })
            }
        }
    }

    func testLongPageMaskMergingPreservesCoverageAndKinds() throws {
        let image = try XCTUnwrap(MosaicRenderer.makeRGBAContext(width: 702, height: 8200)?.makeImage())
        let slices = SensitiveDetector.tiles(width: 702, height: 8200)
        var i = 0
        var expected = [PrivacySuggestion]()
        let page = try RecognizedPage.scan(image, job: .privacy) { _, _ in
            let dy = 8200 - slices[i].maxY
            var local = RecognizedPage()
            for row in 0..<100 {
                let y = CGFloat(row * 82 + 3)
                for height in [75, 11, 35, 5] {
                    let bounds = CGRect(x: CGFloat(row % 4), y: y, width: 101, height: CGFloat(height))
                    guard bounds.minY >= dy, bounds.maxY <= dy + slices[i].height else { continue }
                    let kind: PrivacyKind = height == 11 ? .number : .phone
                    let text = String(row)
                    local.masks.append(.init(id: local.masks.count, kind: kind, text: text, rect: bounds.offsetBy(dx: 0, dy: -dy)))
                    if !expected.contains(where: { $0.kind == kind && $0.rect.contains(bounds) }) {
                        expected.append(.init(id: expected.count, kind: kind, text: text, rect: bounds))
                    }
                }
            }
            i += 1
            return local
        }
        XCTAssertEqual(page.masks.count, expected.count)
        XCTAssertTrue(page.masks == expected)
    }

    func testSameRowsAtTileBoundaryAreNotLost() {
        XCTAssertEqual(SensitiveDetector.tiles(width: 1240, height: 300).count, 1)
        let row = ["A001", "12.00"]
        func page(_ ys: [Int]) -> RecognizedPage {
            var part = RecognizedPage()
            part.rows = Array(repeating: row, count: ys.count)
            part.rowFrames = ys.map { CGRect(x: 1, y: $0, width: 1, height: 22) }
            return part
        }
        var all = page([880, 920, 960])
        var next = page([21, 61, 100, 140])
        next.review[TableCell(2, 0)] = "A00l"
        all.appendRows(next, in: CGRect(x: 0, y: 900, width: 1200, height: 1000))
        XCTAssertEqual(all.rows, Array(repeating: row, count: 5))
        XCTAssertEqual(all.review, [TableCell(3, 0): "A00l"])
        XCTAssertEqual(all.rowFrames.last?.minY, 1040)
    }

    func testFullRowReplacesClippedPartOnlyAtSamePosition() {
        var page = RecognizedPage(), complete = RecognizedPage()
        page.rows = [["X1", ""], ["XX", "1"]]
        page.rowFrames = [CGRect(x: 0, y: 905, width: 2, height: 16), CGRect(x: 0, y: 945, width: 4, height: 20)]
        page.review = [TableCell(0, 0): "XI"]
        complete.rows = [["X1", "2"], ["XX", "1"]]
        complete.rowFrames = [CGRect(x: 0, y: 5, width: 2, height: 21), CGRect(x: 0, y: 45, width: 4, height: 20)]
        page.appendRows(complete, in: CGRect(x: 0, y: 900, width: 360, height: 400))
        XCTAssertEqual(page.rows, complete.rows)
        XCTAssertTrue(page.review.isEmpty)
    }

    func testGarbageOrTruncatedWireMessagesAreRejected() {
        let wire = Pipe()
        try? wire.fileHandleForWriting.write(contentsOf: Data(repeating: 255, count: 20))
        try? wire.fileHandleForWriting.close()
        XCTAssertNil(OCRWire.readRequest(from: wire.fileHandleForReading))
        XCTAssertNil(OCRWire.readResponse(from: wire.fileHandleForReading))
    }

    func testClipboardAndXLSXTypes() {
        let values = [["00432", "-90.50", "2026-07-03", "1234567890123456", " =A2", "<tag>", "1\t2", "@R1", "+21"]]
        let payload = Workbook.clipboard(values)
        XCTAssertEqual(payload.text, "00432\t-90.50\t2026-07-03\t1234567890123456\t' =A2\t<tag>\t1 2\t'@R1\t+21")
        XCTAssertTrue(payload.html.contains("&lt;tag&gt;"))
        XCTAssertTrue(payload.html.contains(#"x:num="-90.50">-90.50</td>"#))
        XCTAssertEqual(Workbook.formatCode("-90.50"), "0.00")
        XCTAssertEqual(Workbook.formatCode("+30.70"), #"\+0.00;-0.00;\+0.00"#)
        XCTAssertNil(Workbook.formatCode("1234"))
        XCTAssertTrue(payload.html.contains("x:str>00432"))
        let data = Workbook.data(values)
        for value in [">00432<", ">1234567890123456<", "<v>-90.50</v>", "<v>21</v>"] {
            XCTAssertNotNil(data.range(of: Data(value.utf8)))
        }
        XCTAssertNil(data.range(of: Data("<f>".utf8)))
        XCTAssertNotNil(data.range(of: Data(#"formatCode="\+0;-0;\+0""#.utf8)))
        XCTAssertNotNil(data.range(of: Data(#"<c r="I1" s="2"><v>21</v></c>"#.utf8)))
    }

    @MainActor func testClipboardPNGAndTIFF() throws {
        let image = makeTextImage(["42"])
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let png = try XCTUnwrap(MosaicRenderer.encodeImage(image, format: .png))
        XCTAssertTrue(ImageClipboard.write(png, to: board))
        XCTAssertEqual(board.data(forType: .png), png)
        XCTAssertTrue(board.types?.contains(.tiff) == true)
        let tiff = try XCTUnwrap(board.data(forType: .tiff))
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: tiff))
        XCTAssertEqual(bitmap.pixelsWide, image.width)
        XCTAssertEqual(bitmap.pixelsHigh, image.height)
    }
}
