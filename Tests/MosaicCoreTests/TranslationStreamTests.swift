import MosaicCore
import XCTest

final class TranslationStreamTests: XCTestCase {
    func testCustomStreamKeepsZeroBasedRowsAndHidesThinking() throws {
        var stream = TranslationStream()
        for line in [": ping", "event: message", "",
                     #"data: {"choices":[{"delta":{"role":"assistant","reasoning_content":"hidden"}}]}"#,
                     #"data: {"choices":[{"delta":{"content":"<thi"}}]}"#,
                     #"data: {"choices":[{"delta":{"content":"nk>隐藏</thi"}}]}"#] {
            XCTAssertEqual(try stream.read(line), .none)
            XCTAssertTrue(stream.text.isEmpty)
        }
        XCTAssertEqual(try stream.read(#"data: {"choices":[{"delta":{"content":"nk>[1] 书\n[0] "}}]}"#), .line)
        XCTAssertEqual(TranslationPlan.completed(stream.text, count: 2, base: 0), [nil, "书"])
        XCTAssertEqual(try stream.read(#"data: {"choices":[{"delta":{"content":"猫"}}]}"#), .content)
        _ = try stream.read(#"data: {"choices":[{"delta":{},"finish_reason":"stop"}]}"#)
        _ = try stream.read(#"data: {"choices":[],"usage":{"total_tokens":32}}"#)
        XCTAssertEqual(try stream.read("data: [DONE]"), .done)
        XCTAssertEqual(try stream.finish(), "[1] 书\n[0] 猫")
    }

    func testServerCanReturnOneJSONMessage() throws {
        var stream = TranslationStream()
        _ = try stream.read("{")
        _ = try stream.read(#""choices":[{"message":{"content":"  你好 \n"}}]}"#)
        XCTAssertEqual(try stream.finish(), "你好")
    }

    func testRefusePartialResultAndTruncatedOutput() throws {
        var stream = TranslationStream()
        _ = try stream.read(#"data: {"choices":[{"delta":{"content":"partial"}}]}"#)
        XCTAssertThrowsError(try stream.finish())
        XCTAssertThrowsError(try stream.read(#"data: {"choices":[{"delta":{},"finish_reason":"length"}]}"#))
        XCTAssertThrowsError(try stream.read(#"data: {"error":{"message":"quota"}}"#))
        var json = TranslationStream()
        _ = try json.read(#"{"choices":[{"message":{"content":"partial"},"finish_reason":"length"}]}"#)
        XCTAssertThrowsError(try json.finish())
    }
}
