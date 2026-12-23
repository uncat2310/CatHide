import Foundation
import XCTest
@testable import MosaicCore

final class UpdateTests: XCTestCase {
    func testScheduleAcrossRestartsAndClockChanges() {
        var now = Date(timeIntervalSince1970: 100000)
        var schedule = UpdateSchedule(last: nil, step: nil)
        XCTAssertEqual(schedule.remaining(at: now, background: false), 0)
        for seconds in [75.0, 180, 900, 14400, 14400] {
            schedule.success(at: now, followUp: true)
            schedule = UpdateSchedule(last: schedule.last, step: schedule.step)
            XCTAssertEqual(schedule.remaining(at: now, background: true), seconds)
            XCTAssertEqual(schedule.remaining(at: now.addingTimeInterval(20), background: true), seconds - 20)
            XCTAssertEqual(schedule.remaining(at: now, background: false), 86400)
            XCTAssertEqual(schedule.remaining(at: now.addingTimeInterval(-1), background: true), 0)
            now.addTimeInterval(seconds)
        }
        now.addTimeInterval(86400)
        schedule.success(at: now, followUp: true)
        XCTAssertEqual(schedule.step, 0)
        schedule.success(at: now, followUp: false)
        XCTAssertEqual(schedule.remaining(at: now, background: true), 14400)
        XCTAssertEqual((0...6).map(UpdateSchedule.retry), [5, 15, 30, 60, 120, 300, 300])
    }

    private let repo = "uncat2310/CatHide"
    private func feed(tag: String = "v2.0.1", hash: String = String(repeating: "a", count: 64),
                      site: String = "https://github.com", prerelease: Bool = false) throws -> Data {
        let name = "CatHide-\(tag)-macOS-universal.zip"
        let base = "\(site)/\(repo)/releases"
        return try JSONSerialization.data(withJSONObject: [
            "tag_name": tag, "html_url": base + "/tag/" + tag, "prerelease": prerelease,
            "assets": [["name": name, "browser_download_url": base + "/download/" + tag + "/" + name,
                        "size": 1234, "digest": "sha256:" + hash]]
        ])
    }

    func testOnlyOfficialNewerReleasesAndPackagesWithDigests() throws {
        let entry = try XCTUnwrap(UpdateChecker.parse(feed(), current: "1.3", repo: repo))
        XCTAssertEqual(entry.package?.bytes, 1234)
        XCTAssertNil(try UpdateChecker.parse(feed(hash: "aa"), current: "1.3", repo: repo)?.package)
        XCTAssertNil(try UpdateChecker.parse(feed(), current: "v2.0.1", repo: repo))
        XCTAssertNil(try UpdateChecker.parse(feed(), current: "v3", repo: repo))
        for tag in ["v1.2beta", "2..1", "v1.2.9.", "v1.3.0-rc1", "-2.2", "1.3.4.1", "3/4"] {
            XCTAssertThrowsError(try UpdateChecker.parse(feed(tag: tag), current: "1.3", repo: repo))
        }
        XCTAssertThrowsError(try UpdateChecker.parse(feed(prerelease: true), current: "1.3", repo: repo))
        XCTAssertThrowsError(try UpdateChecker.parse(feed(site: "https://example.org"), current: "1.3", repo: repo))
        for host in ["http://github.com", "https://github.com.invalid", "https://test@github.com", "https://github.com:444"] {
            XCTAssertFalse(ReleaseSession.allows(URL(string: host)))
        }
    }

    func testRangeMustBelongToThisPackage() throws {
        let offset = ReleaseInfo.Package.startOffset
        XCTAssertEqual(try offset(206, "bytes 7-99/100", 7, 100), 7)
        XCTAssertEqual(try offset(200, nil, 7, 100), 0)
        XCTAssertThrowsError(try offset(206, "bytes 6-99/100", 7, 100))
        XCTAssertThrowsError(try offset(206, nil, 7, 100))
        XCTAssertThrowsError(try offset(416, nil, 7, 100))
    }

    func testHashAfterPartialFileChanges() throws {
        let fm = FileManager.default
        let path = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: path) }
        let entry = ReleaseInfo.Package(url: path, bytes: 3,
            digest: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        try Data("a".utf8).write(to: path)
        XCTAssertEqual(try path.resourceValues(forKeys: [.fileSizeKey]).fileSize, 1)
        let handle = try FileHandle(forWritingTo: path)
        try handle.write(contentsOf: Data("abc".utf8))
        try handle.close()
        XCTAssertEqual(try UpdateArchive.verify(path, package: entry), Data("abc".utf8))
        try Data("abd".utf8).write(to: path)
        XCTAssertThrowsError(try UpdateArchive.verify(path, package: entry))
    }

    func testArchiveRejectsTruncation() {
        for count in [0, 1, 21, 22, 30, 256] {
            XCTAssertThrowsError(try UpdateArchive.extract(Data(repeating: 0, count: count),
                into: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        }
    }
}
