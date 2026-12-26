import AppKit
import XCTest
@testable import MosaicCore

final class DetectionHelperTests: XCTestCase {
    private func phoneImage() -> CGImage {
        let ctx = CGContext(data: nil, width: 700, height: 420, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(.white); ctx.fill(CGRect(x: 0, y: 0, width: 700, height: 420))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        ("联系电话：13800138000" as NSString).draw(at: NSPoint(x: 20, y: 200), withAttributes: [.font: NSFont.systemFont(ofSize: 34)])
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()!
    }

    func testSameImageInProcess() throws {
        let found = try SensitiveDetector.detect(in: phoneImage())
        XCTAssertTrue(found.contains { $0.kind == .phone }, "\(found)")
    }

    func testWireRoundTrip() throws {
        let image = phoneImage()
        let pipe = Pipe()
        // A pipe holds only 64 KB: write from another thread, as the app and helper do.
        let data = try OCRWire.request(for: image)
        let writer = pipe.fileHandleForWriting
        DispatchQueue.global().async { try? writer.write(contentsOf: data) }
        let back = try XCTUnwrap(OCRWire.readRequest(from: pipe.fileHandleForReading))
        XCTAssertEqual(back.image.width, 700); XCTAssertEqual(back.image.height, 420)
        let s = PrivacySuggestion(id: 3, kind: .phone, text: "13800138000", rect: CGRect(x: 1, y: 2, width: 3, height: 4))
        let out = Pipe()
        var page = RecognizedPage()
        page.masks = [s]
        try out.fileHandleForWriting.write(contentsOf: OCRWire.response(page))
        XCTAssertEqual(OCRWire.readResponse(from: out.fileHandleForReading)?.masks, [s])
    }

    private var worker = OCRWire.Worker()

    private func ask(_ image: CGImage, _ job: OCRJob, tile: Int = 0) throws -> RecognizedPage {
        let pipe = Pipe()
        let data = try OCRWire.request(for: image, job: job, tileIndex: tile)
        let writer = pipe.fileHandleForWriting
        DispatchQueue.global().async {
            try? writer.write(contentsOf: data)
            try? writer.close()
        }
        let reply = try XCTUnwrap(try worker.readAnswer(from: pipe.fileHandleForReading))
        let output = Pipe()
        try output.fileHandleForWriting.write(contentsOf: reply)
        try output.fileHandleForWriting.close()
        return try XCTUnwrap(OCRWire.readResponse(from: output.fileHandleForReading))
    }

    func testWorkerSeparatesJobsAndForgetsPreviousPixels() throws {
        let phone = phoneImage()
        let blank = try XCTUnwrap(CGContext(data: nil, width: phone.width, height: phone.height,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        blank.setFillColor(.white)
        blank.fill(CGRect(x: 0, y: 0, width: phone.width, height: phone.height))
        let clean = try XCTUnwrap(blank.makeImage())
        let first = try ask(phone, .privacy)
        XCTAssertEqual(first.masks.map(\.kind), [.phone])
        XCTAssertTrue(first.lines.isEmpty)
        let translation = try ask(phone, .translation)
        XCTAssertTrue(translation.masks.isEmpty)
        XCTAssertFalse(translation.lines.isEmpty)
        XCTAssertTrue(try ask(phone, .reading).masks.isEmpty)
        XCTAssertEqual(try ask(phone, .privacy).masks, first.masks)
        XCTAssertTrue(try ask(clean, .privacy).masks.isEmpty)
        XCTAssertTrue(try ask(clean, .reading).lines.isEmpty)
        XCTAssertEqual(try ask(phone, .privacy).masks, first.masks)
    }

    func testWorkerChecksEveryTileIncludingEditedAndUncachedTail() throws {
        let a = makeTextImage(["Airport"]), b = makeTextImage(["Station"])
        for job in [OCRJob.translation, .reading] {
            for tile in 0...(OCRWire.cacheSlots + 1) {
                let labels = try ask(tile.isMultiple(of: 2) ? a : b, job, tile: tile).lines.map(\.text)
                XCTAssertEqual(labels, [tile.isMultiple(of: 2) ? "Airport" : "Station"])
            }
        }
        XCTAssertEqual(try ask(a, .translation).lines.first?.text, "Airport")
        XCTAssertEqual(try ask(a, .translation, tile: 1).lines.first?.text, "Airport")
        XCTAssertEqual(try ask(b, .translation, tile: 2).lines.first?.text, "Station")
        XCTAssertEqual(try ask(a, .translation, tile: 1000).lines.first?.text, "Airport")
    }

    /// The built helper answers over the pipe and exits once its input is closed.
    func testHelperProcess() throws {
        let products = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let helper = products.appendingPathComponent(DetectionService.helperName)
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: helper.path), "helper not built")
        let p = Process()
        p.executableURL = helper
        let input = Pipe(), output = Pipe()
        p.standardInput = input
        p.standardOutput = output
        try p.run()
        let request = try OCRWire.request(for: phoneImage())
        let writer = input.fileHandleForWriting
        DispatchQueue.global().async { try? writer.write(contentsOf: request) }
        let found = try XCTUnwrap(OCRWire.readResponse(from: output.fileHandleForReading))
        XCTAssertTrue(found.masks.contains { $0.kind == .phone }, "\(found)")
        try input.fileHandleForWriting.close()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
    }
}
