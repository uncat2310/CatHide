import Foundation
import XCTest

/// Tests that run Apple Vision are opt-in. macOS builds a model cache of several GB for every
/// binary it has not seen before, and each `swift test` after a change links a new test binary
/// (and a new CatHideOCR), so running them every time writes ~5 GB per binary to the system disk.
/// Run them with `CATHIDE_VISION_TESTS=1 swift test` before a release or after changing detection.
func requireVisionTests() throws {
    guard ProcessInfo.processInfo.environment["CATHIDE_VISION_TESTS"] == "1" else {
        throw XCTSkip("Vision 识别测试默认跳过；用 CATHIDE_VISION_TESTS=1 swift test 运行")
    }
}
