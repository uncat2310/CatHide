import CoreGraphics
import XCTest
@testable import MosaicCore

final class ScrollBufferTests: XCTestCase {
    /// Each column scrolls independently. Leave the other list visible and
    /// mark the chrome using different row values for header and footer.
    func testChromeAndTwoIndependentPanes() throws {
        let w = 48, h = 720
        for (header, footer) in [(170, 140), (55, 198), (218, 47), (0, 0)] {
            for left in [true, false] {
                func source(_ offset: Int) -> [UInt8] {
                    var data = [UInt8]()
                    for y in 0..<h {
                        for x in 0..<w {
                            let moves = y >= header && y < h - footer && (left ? x < 30 : x >= 18)
                            let n = moves ? y + offset : y
                            data.append(UInt8(truncatingIfNeeded: n * 5 + n * x + n * n / 7 + 17 * x))
                        }
                    }
                    return data
                }

                let a = source(0)
                for d in [17, 113, 238] {
                    let b = source(d)
                    let result = ScrollMatch.alignment(a, b, columns: w)
                    XCTAssertEqual(result.motion, .shift(d))
                    guard result.motion == .shift(d) else { continue }
                    XCTAssertGreaterThanOrEqual(result.seam - d, header)
                    XCTAssertLessThanOrEqual(result.seam, h - footer)
                    let out = Array(a.prefix(result.seam * w)) + Array(b.dropFirst((result.seam - d) * w))
                    XCTAssertEqual(out.count, (h + d) * w)
                    for y in 0..<(h + d) {
                        let observed = out[y*w + 24]
                        let expected = y < h - footer ? a[y*w + 24] : b[(y-d)*w + 24]
                        XCTAssertEqual(observed, expected)
                    }
                }
            }
        }
    }

    func testRetainedImageOwnsOnlyCommittedRows() throws {
        let w = 333
        let context = try XCTUnwrap(CGContext(data: nil, width: w, height: 50, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        for y in 0..<50 {
            context.setFillColor(red: CGFloat(y * 5) / 255, green: 0, blue: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: 49 - y, width: w, height: 1))
        }
        let image = try XCTUnwrap(context.makeImage())
        let result: CGImage = try {
            let output = try XCTUnwrap(ScrollBuffer(width: w))
            XCTAssertEqual(output.maxHeight, 100000)
            XCTAssertNil(output.finish())
            XCTAssertFalse(output.append(image, rows: -1..<1))
            XCTAssertFalse(output.append(image, rows: 22..<51))
            XCTAssertTrue(output.append(image, rows: 10..<29))
            XCTAssertTrue(output.append(image, rows: 36..<50))
            let result = try XCTUnwrap(output.finish())
            XCTAssertFalse(output.append(image, rows: 0..<3))
            XCTAssertNil(output.finish())
            return result
        }()
        XCTAssertEqual(result.height, 33)
        let bytes = try XCTUnwrap(result.dataProvider?.data)
        let pointer = try XCTUnwrap(CFDataGetBytePtr(bytes))
        for (i, y) in (Array(10..<29) + Array(36..<50)).enumerated() {
            XCTAssertEqual(Int(pointer[i * result.bytesPerRow]), y * 5)
        }
        XCTAssertNil(ScrollBuffer(width: 0))
        XCTAssertEqual(ScrollBuffer(width: 1920)?.maxHeight, 69905)
    }
}
