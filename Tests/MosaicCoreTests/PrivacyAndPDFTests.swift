import AppKit
import CoreGraphics
import CoreText
@testable import MosaicCore
import PDFKit
import XCTest

final class SensitiveRulesTests: XCTestCase {
    /// A line whose characters sit 10px apart (top-left origin), spaces without a box.
    private func line(_ text: String, y: CGFloat = 0, x: CGFloat = 0) -> RecognizedTextLine {
        var glyphs: [CGRect?] = []
        var i = 0
        for unit in text.utf16 {
            glyphs.append(unit == 0x20 ? nil : CGRect(x: x + CGFloat(i) * 10, y: y, width: 10, height: 20))
            i += 1
        }
        return RecognizedTextLine(text: text, glyphs: glyphs)
    }

    private func kinds(_ text: String) -> [(PrivacyKind, String)] {
        SensitiveRules.matchLine(line(text)).map { ($0.kind, $0.text) }
    }

    func testOneTimeCodesAndOrganizationsAreDistinctFromPostalCodesAndCards() {
        for label in ["验证码：527198", "OTP 527198", "Your verification code is 527198.", "Code 527198"] {
            let hits = kinds(label)
            XCTAssertEqual(hits.map { $0.0.rawValue }, ["otp"])
            XCTAssertEqual(hits.map { $0.1 }, ["527198"])
        }
        for label in ["Status code 404", "ZIP code 527198", "Code 12", "527198", "验证码 123456789"] {
            XCTAssertFalse(kinds(label).contains { $0.0.rawValue == "otp" })
        }
        XCTAssertEqual(kinds("CVV: 125").first?.0, .card)
        XCTAssertEqual(kinds("杭州市示例小学").first?.0.rawValue, "org")
        XCTAssertEqual(kinds("示例大学").first?.0.rawValue, "org")
        XCTAssertFalse(kinds("我们大学毕业").contains { $0.0.rawValue == "org" })
        XCTAssertTrue(kinds("浙江省杭州市示例区").contains { $0.0 == .address })
    }

    func testUnavailableOrTruncatedGlyphsAndUTF16Offsets() {
        let box = CGRect(x: 55, y: 30, width: 9, height: 18)
        let missing = RecognizedTextLine(text: "电话：13912345678", glyphs: [box])
        XCTAssertTrue(SensitiveRules.matchLine(missing).isEmpty)
        XCTAssertNil(SensitiveRules.union([box], 5, 11))
        XCTAssertNil(SensitiveRules.union([box], 0, -1))
        XCTAssertNil(SensitiveRules.union([box], 1, 0))
        XCTAssertEqual(SensitiveRules.union([box, nil], -4, 6), box)
        let incomplete = RecognizedTextLine(text: "：  李四", glyphs: [box])
        let heading = line("姓名", y: 30)
        XCTAssertTrue(SensitiveRules.matchAcrossLines([heading, incomplete]).isEmpty)
        XCTAssertEqual(SensitiveRules.matchAcrossLines([heading, line("：  李四", y: 30, x: 55)]).first?.rect.minX, 85)
        let label = "📱 电话："
        let detected = SensitiveRules.matchLine(line(label + "13912345678"))
        XCTAssertEqual(detected.first(where: { $0.kind == .phone })?.rect.minX, CGFloat(label.utf16.count * 10))
    }

    func testPhonesEmailsAndIDs() {
        XCTAssertTrue(kinds("电话：13912345678").contains { $0 == (.phone, "13912345678") })
        XCTAssertTrue(kinds("Call +65 9123 4567 now").contains { $0.0 == .phone })
        XCTAssertTrue(kinds("邮箱 demo.user@example.com").contains { $0 == (.email, "demo.user@example.com") })
        XCTAssertTrue(kinds("身份证号 110101199003071234").contains { $0.0 == .id })
        XCTAssertTrue(kinds("NRIC S1234567D").contains { $0.0 == .id })
    }

    func testAdjacentPhonesCanBeToggledSeparatelyWhileOrdersStayCovered() {
        let digits = "13800138000 13912345678"
        let hits = SensitiveRules.matchLine(line("📱 " + digits))
        XCTAssertEqual(hits.map(\.kind), [.phone, .phone])
        XCTAssertEqual(hits.map(\.text), ["13800138000", "13912345678"])
        XCTAssertEqual(hits.map(\.rect.minX), [30, 150])
        XCTAssertEqual(kinds("订单号：" + digits).map { $0.1 }, [digits])
    }

    func testCardsNeedLuhn() {
        XCTAssertTrue(kinds("4111 1111 1111 1111").contains { $0.0 == .card })
        XCTAssertFalse(kinds("4111 1111 1111 1112").contains { $0.0 == .card })
    }

    func testNamesAndAddresses() {
        XCTAssertTrue(kinds("收件人：林小满").contains { $0 == (.name, "林小满") })
        XCTAssertTrue(kinds("王先生你好").contains { $0.0 == .name && $0.1 == "王先生" })
        XCTAssertTrue(kinds("Dear John Smith,").contains { $0 == (.name, "John Smith") })
        XCTAssertTrue(kinds("地址：广东省深圳市南山区示例路188号").contains { $0.0 == .address })
        XCTAssertTrue(kinds("Blk 123 Ang Mo Kio Ave 3 #12-34").contains { $0.0 == .address })
        XCTAssertTrue(kinds("林小满").contains { $0 == (.name, "林小满") })
        XCTAssertFalse(kinds("黄色").contains { $0.0 == .name })
    }

    func testMatchCoversOnlyTheValue() throws {
        let found = try XCTUnwrap(SensitiveRules.matchLine(line("姓名：张三")).first)
        // "姓名：" is 3 characters → the name starts at x = 30.
        XCTAssertEqual(found.rect.minX, 30, accuracy: 0.1)
        XCTAssertEqual(found.rect.width, 20, accuracy: 0.1)
    }

    func testFormCellsAndColumns() {
        let label = line("姓名", y: 0, x: 0)
        let value = line("李四", y: 0, x: 80)
        XCTAssertEqual(SensitiveRules.matchAcrossLines([label, value]).map(\.text), ["李四"])

        let header = line("姓名", y: 0, x: 0)
        let rows = [line("张三", y: 30), line("王小明", y: 60)]
        XCTAssertEqual(Set(SensitiveRules.matchAcrossLines([header] + rows).map(\.text)), ["张三", "王小明"])
    }

    func testFormMatchingAndMaskOverlapAcrossBandEdges() {
        var lines: [RecognizedTextLine] = []
        var hits: [SensitiveFinding] = []
        for i in 0..<80 {
            let y = CGFloat(i * 80 - 12)
            lines += [line("姓名", y: y), line("李四", y: y + 4, x: 100), line("张三", y: y + 2, x: 160)]
            let r = CGRect(x: 3, y: y, width: 100, height: 20)
            hits.append(SensitiveFinding(kind: .phone, text: "keep", rect: r))
            hits.append(SensitiveFinding(kind: .phone, text: "duplicate", rect: r.offsetBy(dx: 0, dy: 5)))
        }
        let names = SensitiveRules.matchAcrossLines(lines.reversed())
        XCTAssertEqual(names.count, 80)
        XCTAssertTrue(names.allSatisfy { $0.text == "李四" })
        let masks = SensitiveRules.dedupe(hits)
        XCTAssertEqual(masks.count, 80)
        XCTAssertTrue(masks.allSatisfy { $0.text == "keep" })
    }

    func testDedupeDropsInnerBoxes() {
        let big = SensitiveFinding(kind: .address, text: "a", rect: CGRect(x: 0, y: 0, width: 100, height: 20))
        let inner = SensitiveFinding(kind: .number, text: "b", rect: CGRect(x: 10, y: 2, width: 20, height: 16))
        XCTAssertEqual(SensitiveRules.dedupe([inner, big]).count, 1)
    }

    func testFamilyTablesAndHistory() {
        let row = kinds("父亲江敏和19680822群众湖南平江中学教师")
        XCTAssertTrue(row.contains { $0 == (.name, "江敏和") }, "\(row)")
        XCTAssertTrue(row.contains { $0 == (.birth, "19680822") }, "\(row)")
        XCTAssertTrue(kinds("继母：江春玉 19700224").contains { $0 == (.name, "江春玉") })
        // School and work periods are not numbers to hide.
        XCTAssertTrue(kinds("200609-201208 湖南省岳阳市平江县中学 毕业").filter { $0.0 == .number }.isEmpty)
        // "父亲高兴地说" is a sentence, not a name.
        XCTAssertFalse(kinds("父亲高兴地说").contains { $0.0 == .name })
        // A label inside a sentence without a colon is not a name.
        XCTAssertFalse(kinds("请自备黑色墨水签字笔参加笔试").contains { $0.0 == .name })
    }

    func testTaggerNamesNeedASurname() {
        XCTAssertTrue(SensitiveRules.looksLikeChineseName("林小满"))
        XCTAssertTrue(SensitiveRules.looksLikeChineseName("欧阳娜娜"))
        XCTAssertFalse(SensitiveRules.looksLikeChineseName("签字笔"))
        XCTAssertFalse(SensitiveRules.looksLikeChineseName("黄色"))
    }

    func testWarmUpTakesTheColdStart() throws {
        let t0 = Date()
        _ = try SensitiveDetector.detect(in: makeTextImage(["电话 Test 123"]))
        let cold = Date().timeIntervalSince(t0)
        let page = makeTextImage(["收件人：林小满", "手机：13912345678"])
        let t1 = Date()
        _ = try SensitiveDetector.detect(in: page)
        let warm = Date().timeIntervalSince(t1)
        print("warm-up (cold model) \(cold)s, first real detect after it \(warm)s")
        XCTAssertLessThan(warm, 2)
    }

    func testTilesCoverLongImages() {
        let tiles = SensitiveDetector.tiles(width: 1000, height: 6000)
        XCTAssertGreaterThan(tiles.count, 3)
        XCTAssertEqual(tiles.first?.minY, 0)
        XCTAssertEqual(tiles.last?.maxY, 6000)
        XCTAssertEqual(SensitiveDetector.tiles(width: 800, height: 600).count, 1)
    }
}

/// Draws lines of text on white, like a screenshot or a scanned form.
func makeTextImage(_ lines: [String], width: Int = 1400, lineHeight: CGFloat = 70) -> CGImage {
    let height = Int(lineHeight * CGFloat(lines.count + 1))
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    drawText(lines, in: ctx, height: CGFloat(height), lineHeight: lineHeight, fontSize: 34)
    return ctx.makeImage()!
}

func drawText(_ lines: [String], in ctx: CGContext, height: CGFloat, lineHeight: CGFloat, fontSize: CGFloat, x: CGFloat = 40) {
    let font = CTFontCreateWithName("PingFang SC" as CFString, fontSize, nil)
    for (i, text) in lines.enumerated() {
        let attr = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 0, green: 0, blue: 0, alpha: 1),
        ])
        let ctLine = CTLineCreateWithAttributedString(attr)
        ctx.textPosition = CGPoint(x: x, y: height - lineHeight * CGFloat(i + 1))
        CTLineDraw(ctLine, ctx)
    }
}

final class SensitiveDetectorTests: XCTestCase {
    func testFindsTextOnAnImage() throws {
        let image = makeTextImage([
            "收件人：林小满",
            "手机：13912345678",
            "地址：广东省深圳市南山区示例路188号",
            "Email: demo.user@example.com",
            "今天天气很好，我们去公园散步。",
        ])
        let found = try SensitiveDetector.detect(in: image)
        let kinds = Set(found.map(\.kind))
        print("detected:", found.map { "\($0.kind.rawValue)=\($0.text) \($0.rect.integral)" })
        XCTAssertTrue(kinds.isSuperset(of: [.name, .phone, .address, .email]), "\(found)")
        // Nothing from the harmless last line (bottom of the image, y < 140 in bottom-left space).
        XCTAssertFalse(found.contains { $0.rect.maxY < 120 })
        // The phone box covers the number, not the label (label is ~3 chars × 34pt from x=40).
        let phone = try XCTUnwrap(found.first { $0.kind == .phone })
        XCTAssertGreaterThan(phone.rect.minX, 110)
    }
}

final class PDFSupportTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = TestFiles.directory.appendingPathComponent("cathide-pdf-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    /// A text PDF: A4 pages, the last one landscape.
    static func writeTextPDF(to url: URL, pages: Int) {
        var box = CGRect(x: 0, y: 0, width: 595, height: 842)
        let ctx = CGContext(url as CFURL, mediaBox: &box, nil)!
        for p in 0..<pages {
            var pageBox = p == pages - 1 ? CGRect(x: 0, y: 0, width: 842, height: 595) : box
            ctx.beginPage(mediaBox: &pageBox)
            drawText([
                "第 \(p + 1) 页",
                "姓名：张三",
                "电话：13912345678",
                "邮箱 page\(p + 1)@example.com",
            ], in: ctx, height: pageBox.height, lineHeight: 30, fontSize: 14, x: 60)
            ctx.endPage()
        }
        ctx.closePDF()
    }

    @MainActor
    func testInterruptedDetectionNeverClaimsUncheckedPagesAreSafe() async throws {
        let url = dir.appendingPathComponent("three.pdf")
        Self.writeTextPDF(to: url, pages: 3)
        let state = MosaicDocumentState()
        state.loadImages(from: [url])
        let item = try XCTUnwrap(state.currentItem)
        let box = PrivacySuggestion(id: 1, kind: .phone, text: "13912345678", rect: CGRect(x: 60, y: 60, width: 300, height: 40))
        let session = MosaicDocumentState.SuggestionSession(itemID: item.id, list: [box], off: [], wholeDocument: true)
        state.suggestions = session
        let run = Task { await state.applySuggestions() }
        for _ in 0..<200 where state.busyMessage == nil { await Task.yield() }
        XCTAssertNotNil(state.busyMessage)
        state.cancelBusyWork()
        await run.value
        XCTAssertNil(state.busyMessage)
        XCTAssertNil(state.errorMessage)
        XCTAssertEqual(state.toastMessage, "已停止识别")
        XCTAssertEqual(state.queue.map(\.strokes.count), [1, 0, 0])
        state.undo()
        state.suggestions = session
        PDFDocumentStore.shared.remove(try XCTUnwrap(item.pdfPage?.documentID))
        await state.applySuggestions()
        XCTAssertTrue(state.errorMessage?.contains("第 2 页识别失败") == true)
        XCTAssertNil(state.busyMessage)
        XCTAssertEqual(state.queue.map(\.strokes.count), [1, 0, 0])
        XCTAssertFalse(state.toastMessage?.contains("未发现") == true)
    }

    @MainActor
    func testSwitchingDocumentDiscardsPendingDetections() async throws {
        let url = dir.appendingPathComponent("detect.pdf")
        Self.writeTextPDF(to: url, pages: 2)
        let state = MosaicDocumentState()
        state.loadImages(from: [url])
        let run = Task { await state.startAutoDetect() }
        for _ in 0..<200 where state.busyMessage == nil { await Task.yield() }
        XCTAssertNotNil(state.busyMessage)
        state.selectNextPage()
        XCTAssertNil(state.busyMessage)
        await run.value
        XCTAssertNil(state.suggestions)
        XCTAssertNil(state.errorMessage)
        XCTAssertEqual(state.pageNumber?.current, 2)
    }

    @MainActor
    func testOpenRenderDetectAndExport() async throws {
        let url = dir.appendingPathComponent("测试.pdf")
        Self.writeTextPDF(to: url, pages: 3)

        let state = MosaicDocumentState()
        state.loadImages(from: [url])
        XCTAssertEqual(state.queue.count, 3)
        XCTAssertEqual(state.pageNumber?.total, 3)
        XCTAssertEqual(state.effectStyle, .blur)
        let first = try XCTUnwrap(state.originalImage)
        // 200 dpi: 595pt → 1653px.
        XCTAssertEqual(first.width, 1653)

        let t1 = Date()
        await state.startAutoDetect()
        print("first page detect took", Date().timeIntervalSince(t1))
        let session = try XCTUnwrap(state.suggestions)
        XCTAssertTrue(Set(session.list.map(\.kind)).isSuperset(of: [.name, .phone, .email]), "\(session.list)")
        // Skip every email here: whole-document apply must skip emails on the other pages too.
        state.toggleSuggestions(session.ids(of: .email), on: false)
        let picked = try XCTUnwrap(state.suggestions).pickedCount
        XCTAssertEqual(picked, session.list.count - session.ids(of: .email).count)
        let t0 = Date()
        await state.applySuggestions()
        print("whole-document apply took", Date().timeIntervalSince(t0))
        XCTAssertNil(state.suggestions)
        XCTAssertEqual(state.strokes.count, picked)
        XCTAssertTrue(state.queue[1].strokes.count >= 2, "\(state.queue[1].strokes.count)")
        XCTAssertTrue(state.queue[2].hasEdits)

        // One undo removes the whole apply on this page.
        state.undo()
        XCTAssertTrue(state.strokes.isEmpty)
        state.redo()
        XCTAssertEqual(state.strokes.count, picked)

        // Pager and on-demand pages.
        state.selectNextPage()
        XCTAssertEqual(state.pageNumber?.current, 2)
        state.selectNextPage()
        XCTAssertEqual(state.originalImage?.width, PDFDocumentStore.pixelSize(forPageSize: CGSize(width: 842, height: 595)).width)

        let out = dir.appendingPathComponent("out.pdf")
        try state.exportImage(to: out)
        let exported = try XCTUnwrap(PDFDocument(url: out))
        XCTAssertEqual(exported.pageCount, 3)
        XCTAssertEqual(exported.page(at: 0)?.bounds(for: .mediaBox).size, CGSize(width: 595, height: 842))
        XCTAssertEqual(exported.page(at: 2)?.bounds(for: .mediaBox).size, CGSize(width: 842, height: 595))
        // Image-only: no text left in the file.
        XCTAssertEqual((exported.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines), "")
        XCTAssertTrue(state.queue.allSatisfy(\.isExported))

        // And OCR of the exported page no longer finds the phone number.
        let page2 = try XCTUnwrap(PDFDocumentStore.shared.renderPage(
            documentID: PDFDocumentStore.shared.register(exported), index: 1))
        let again = try SensitiveDetector.detect(in: page2)
        XCTAssertFalse(again.contains { $0.kind == .phone }, "\(again)")
        XCTAssertTrue(again.contains { $0.kind == .email }, "emails were skipped: \(again)")
    }

    @MainActor
    func testPasswordProtectedPDF() throws {
        let plain = dir.appendingPathComponent("plain.pdf")
        Self.writeTextPDF(to: plain, pages: 2)
        let doc = try XCTUnwrap(PDFDocument(url: plain))
        let locked = dir.appendingPathComponent("locked.pdf")
        XCTAssertTrue(doc.write(to: locked, withOptions: [.userPasswordOption: "cathide-test", .ownerPasswordOption: "cathide-owner"]))
        XCTAssertTrue(try XCTUnwrap(PDFDocument(url: locked)).isLocked)

        let state = MosaicDocumentState()
        var asked: [Bool] = []
        state.pdfPasswordProvider = { _, wrong in
            asked.append(wrong)
            return asked.count == 1 ? "wrong" : "cathide-test"
        }
        state.loadImages(from: [locked])
        XCTAssertEqual(asked, [false, true])
        XCTAssertEqual(state.queue.count, 2)
        XCTAssertNotNil(state.originalImage)

        let cancelled = MosaicDocumentState()
        cancelled.pdfPasswordProvider = { _, _ in nil }
        cancelled.loadImages(from: [locked])
        XCTAssertTrue(cancelled.queue.isEmpty)
    }

    @MainActor
    func testUnreadableDocumentDoesNotHideAnotherImportOrLoseItsWarning() throws {
        let broken = dir.appendingPathComponent("broken.pdf")
        try Data("invalid".utf8).write(to: broken)
        let ok = dir.appendingPathComponent("good.pdf")
        Self.writeTextPDF(to: ok, pages: 2)
        let state = MosaicDocumentState()
        defer { state.closeAllImages() }
        state.loadImages(from: [broken, ok])
        XCTAssertEqual(state.fileName, "good.pdf")
        XCTAssertEqual(state.queue.count, 2)
        XCTAssertTrue(state.errorMessage?.contains("broken.pdf") == true)
        state.selectNext()
        XCTAssertEqual(state.currentIndex, 1)
        XCTAssertNil(state.errorMessage)
    }

    @MainActor
    func testPDFExportKeepsPageOrderSizesAndLastPage() throws {
        let url = dir.appendingPathComponent("order.pdf")
        for count in [1, 5, 8] {
            try PDFSupport.writeImagePDF(count: count, to: url) { i in
                let width = i.isMultiple(of: 2) ? 768 : 64
                let context = try XCTUnwrap(MosaicRenderer.makeRGBAContext(width: width, height: 128))
                context.setFillColor(gray: CGFloat(i) / 8, alpha: 1)
                context.fill(CGRect(x: 0, y: 0, width: width, height: 128))
                return (try XCTUnwrap(context.makeImage()), CGSize(width: 100 + i, height: 128))
            }
            let doc = try XCTUnwrap(CGPDFDocument(url as CFURL))
            XCTAssertEqual(doc.numberOfPages, count)
            for i in 0..<count {
                let page = try XCTUnwrap(doc.page(at: i + 1))
                XCTAssertEqual(page.getBoxRect(.mediaBox).size, CGSize(width: 100 + i, height: 128))
                let ctx = try XCTUnwrap(MosaicRenderer.makeRGBAContext(width: 1, height: 1))
                ctx.translateBy(x: -50, y: -64)
                ctx.drawPDFPage(page)
                let pixel = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
                XCTAssertEqual(Double(pixel[0]), Double(i) * 255 / 8, accuracy: 3)
            }
        }
    }

    func testInterruptedPDFExportPreservesDestinationAndCleansTemporaryPageData() throws {
        let url = dir.appendingPathComponent("keep.pdf")
        Self.writeTextPDF(to: url, pages: 2)
        let expected = try Data(contentsOf: url)
        let image = try XCTUnwrap(MosaicRenderer.makeMaskContext(width: 60, height: 100)?.makeImage())
        var requested = [Int]()
        XCTAssertThrowsError(try PDFSupport.writeImagePDF(count: 5, to: url) { index in
            requested.append(index)
            if index == 2 { throw MosaicRenderError.invalidImageFile }
            return (image, CGSize(width: 60, height: 100))
        })
        XCTAssertEqual(requested, [0, 1, 2])
        XCTAssertEqual(try Data(contentsOf: url), expected)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["keep.pdf"])
        XCTAssertThrowsError(try PDFSupport.writeImagePDF(pages: [], to: url))
        XCTAssertThrowsError(try PDFSupport.writeImagePDF(pages: [(image, CGSize(width: CGFloat.nan, height: 90))], to: url))
        XCTAssertEqual(try Data(contentsOf: url), expected)
    }

    @MainActor
    func testBatchExportWritesOnePDFPerDocument() throws {
        let a = dir.appendingPathComponent("a.pdf")
        Self.writeTextPDF(to: a, pages: 2)
        let state = MosaicDocumentState()
        state.loadImages(from: [a])
        state.commitStroke(MosaicStroke(tool: .rectangle, rect: CGRect(x: 10, y: 10, width: 100, height: 100)))
        XCTAssertEqual(state.batchExportCount, 1)
        let outDir = dir.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        XCTAssertEqual(try state.batchExportModified(to: outDir), 1)
        let files = try FileManager.default.contentsOfDirectory(atPath: outDir.path)
        XCTAssertEqual(files, ["a_cathide.pdf"])
        XCTAssertEqual(PDFDocument(url: outDir.appendingPathComponent("a_cathide.pdf"))?.pageCount, 2)
    }

    @MainActor
    func testPDFReviewBlocksEveryExportAndCompletedTranslationIsBakedOnce() throws {
        let src = dir.appendingPathComponent("proof.pdf")
        let out = dir.appendingPathComponent("single.pdf")
        Self.writeTextPDF(to: src, pages: 2)
        let state = MosaicDocumentState()
        state.loadImages(from: [src])
        let original = try XCTUnwrap(state.originalImage)
        let current = try XCTUnwrap(state.currentItem)
        let mask = PrivacySuggestion(id: 1, kind: .email, text: "qa@example.com", rect: CGRect(x: 14, y: 18, width: 86, height: 10))
        state.suggestions = .init(itemID: current.id, list: [mask], off: [], wholeDocument: true)
        XCTAssertNil(state.renderFinalImage())
        XCTAssertThrowsError(try state.exportImage(to: out))
        XCTAssertThrowsError(try state.batchExportModified(to: dir))
        state.cancelSuggestions()
        let id = state.beginTranslationPreview()
        state.updateTranslationDraft(original, id: id)
        XCTAssertThrowsError(try state.exportImage(to: out))
        XCTAssertThrowsError(try state.batchExportModified(to: dir))
        XCTAssertFalse(FileManager.default.fileExists(atPath: out.path))

        // A distinct colour lets us check which page was actually encoded.
        let ctx = try XCTUnwrap(CGContext(data: nil, width: original.width, height: original.height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(red: 0, green: 0.9, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: original.width, height: original.height))
        state.updateTranslationPreview(try XCTUnwrap(ctx.makeImage()), id: id)
        XCTAssertEqual(state.batchExportCount, 1)
        XCTAssertEqual(try state.batchExportModified(to: dir), 1)
        try state.exportImage(to: out)
        for url in [out, dir.appendingPathComponent("proof_cathide.pdf")] {
            let doc = try XCTUnwrap(PDFDocument(url: url))
            XCTAssertEqual(doc.pageCount, 2)
            XCTAssertEqual(doc.page(at: 0)?.bounds(for: .mediaBox).size, CGSize(width: 595, height: 842))
            XCTAssertEqual(doc.page(at: 1)?.bounds(for: .mediaBox).size, CGSize(width: 842, height: 595))
            let store = PDFDocumentStore.shared
            let documentID = store.register(doc)
            defer { store.remove(documentID) }
            for index in 0..<2 {
                let page = try XCTUnwrap(store.renderPage(documentID: documentID, index: index))
                let bitmap = NSBitmapImageRep(cgImage: page)
                let color = try XCTUnwrap(bitmap.colorAt(x: page.width / 2, y: page.height / 2)?.usingColorSpace(.sRGB))
                XCTAssertGreaterThan(color.greenComponent, 0.7)
                XCTAssertEqual(color.redComponent, index == 0 ? 0 : 1, accuracy: 0.12)
            }
        }
    }

    @MainActor
    func testRotatedPageRendersUpright() throws {
        let plain = dir.appendingPathComponent("plain.pdf")
        Self.writeTextPDF(to: plain, pages: 2)
        let doc = try XCTUnwrap(PDFDocument(url: plain))
        doc.page(at: 0)?.rotation = 90
        let rotated = dir.appendingPathComponent("rotated.pdf")
        XCTAssertTrue(doc.write(to: rotated))

        let state = MosaicDocumentState()
        state.loadImages(from: [rotated])
        let image = try XCTUnwrap(state.originalImage)
        XCTAssertGreaterThan(image.width, image.height)
        XCTAssertEqual(state.currentPDFPage?.pageSize, CGSize(width: 842, height: 595))
        // Rotated 90° clockwise the text reads top-to-bottom, so OCR of an upright render
        // must not find the line; rotate the render back and it reads again.
        if let out = ProcessInfo.processInfo.environment["CATHIDE_DUMP"],
           let data = MosaicRenderer.encodeImage(image, format: .png) {
            try data.write(to: URL(fileURLWithPath: out))
        }
        let back = MosaicRenderer.rotateImage(image, quarterTurns: 3)
        let found = try SensitiveDetector.detect(in: back)
        XCTAssertTrue(found.contains { $0.kind == .phone }, "\(found)")
    }
}
