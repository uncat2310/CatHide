import Foundation

/// XCTest can replace TMPDIR when starting a test host. Allow image, video,
/// archive and workbook tests to use the caller's scratch volume explicitly.
enum TestFiles {
    static let directory: URL = {
        guard let path = ProcessInfo.processInfo.environment["CATHIDE_TEST_TMPDIR"], !path.isEmpty else {
            return FileManager.default.temporaryDirectory
        }
        return URL(fileURLWithPath: path, isDirectory: true)
    }()
}
