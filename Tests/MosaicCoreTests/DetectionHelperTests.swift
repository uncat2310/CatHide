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
