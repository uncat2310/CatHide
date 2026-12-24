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
