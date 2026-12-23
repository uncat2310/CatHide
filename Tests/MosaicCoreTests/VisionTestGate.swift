import CoreImage
@testable import MosaicCore
import XCTest

/// Only the OCR result panel may receive Vision barcode payloads.
/// Privacy detection needs the bounding box and translation needs neither.
final class VisionTestGate: XCTestCase {
    func testQRCodeAndBarcode() throws {
        let ci = CIContext(options: [.useSoftwareRenderer: true])
        for type in ["CIQRCodeGenerator", "CICode128BarcodeGenerator"] {
            let filter = try XCTUnwrap(CIFilter(name: type))
            filter.setValue(Data("CatHide-018".utf8), forKey: "inputMessage")
            let code = try XCTUnwrap(filter.outputImage).transformed(by: CGAffineTransform(scaleX: 4, y: 4))
            let image = try XCTUnwrap(ci.createCGImage(code, from: code.extent))
            let read = try RecognizedPage.local(image, job: .reading)
            XCTAssertTrue(read.codes.contains("CatHide-018"))
            let privacy = try RecognizedPage.local(image, job: .privacy)
            XCTAssertTrue(privacy.masks.contains { $0.kind == .code })
            XCTAssertTrue(privacy.codes.isEmpty)
            XCTAssertFalse(privacy.masks.contains { $0.text.contains("CatHide-018") })
            let translation = try RecognizedPage.local(image, job: .translation)
            XCTAssertTrue(translation.codes.isEmpty)
            XCTAssertTrue(translation.masks.isEmpty)
        }
    }
}
