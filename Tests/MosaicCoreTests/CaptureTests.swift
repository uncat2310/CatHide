@preconcurrency import AVFoundation
@preconcurrency import ScreenCaptureKit
import XCTest

@testable import MosaicCore

final class CaptureTests: XCTestCase {
    func testVideoSettings() {
        let p = VideoProfile(width: 5120, height: 2880, resolution: 1440, rate: 120, refresh: 120, hevc: true)
        XCTAssertEqual([p.width, p.height, p.fps], [2560, 1440, 120])
        let q = VideoProfile(width: 1081, height: 1921, resolution: 1080, rate: 120, refresh: 60, hevc: false)
        XCTAssertEqual([q.width, q.height, q.fps], [1080, 1920, 60])
        let r = VideoProfile(width: 501, height: 303, resolution: 1440, rate: 30, refresh: 120, hevc: true)
        XCTAssertEqual([r.width, r.height, r.fps], [500, 302, 30])
        XCTAssertLessThan(q.bitrate, 5_000_000)
        XCTAssertLessThan(p.bitrate, 12_000_000)
    }
    func testScreenshotRowOrder() throws {
        let ctx = try XCTUnwrap(
            CGContext(
                data: nil, width: 300, height: 800, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        for y in 0..<800 {
            ctx.setFillColor(gray: CGFloat((y * y / 19 + 7 * y) % 251) / 251, alpha: 1)
            ctx.fill(CGRect(x: 0, y: y, width: 300, height: 1))
        }
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 799, width: 300, height: 1))
        let image = try XCTUnwrap(ctx.makeImage())
        let first = ScrollMatch.signature(
            try XCTUnwrap(image.cropping(to: CGRect(x: 0, y: 0, width: 300, height: 500))))
        let next = ScrollMatch.signature(
            try XCTUnwrap(image.cropping(to: CGRect(x: 0, y: 175, width: 300, height: 500))))
        XCTAssertEqual(first.first, 255)
        XCTAssertEqual(ScrollMatch.compare(first, next, columns: 48), .shift(175))
    }
    func testScrollMatch() {
        var signal: [UInt8] = []
        for i in 0..<800 { for x in 0..<8 { signal.append(UInt8(truncatingIfNeeded: i * i / 13 + x * i * 7)) } }
        let a = Array(signal.prefix(4000))
        let b = Array(signal.dropFirst(8 * 187).prefix(4000))
        XCTAssertEqual(ScrollMatch.compare(a, b, columns: 8), .shift(187))
        XCTAssertEqual(ScrollMatch.compare(a, a, columns: 8), .stationary)
        XCTAssertEqual(ScrollMatch.compare(a, a.reversed(), columns: 8), .uncertain)
        let pattern = (0..<4000).map { UInt8($0 % 16) }
        XCTAssertEqual(
            ScrollMatch.compare(pattern, Array(pattern.dropFirst(8)) + pattern.prefix(8), columns: 8), .uncertain)
    }
    func testStationaryNeighbourOnEitherSide() throws {
        func pane(_ moving: Range<Int>, offset: Int) throws -> CGImage {
            let ctx = try XCTUnwrap(
                CGContext(
                    data: nil, width: 400, height: 400, bitsPerComponent: 8, bytesPerRow: 400,
                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
            let pixels = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
            for y in 0..<400 {
                for x in 0..<400 {
                    let n = moving.contains(x) ? y + offset : y
                    pixels[y * 400 + x] = UInt8(truncatingIfNeeded: n * n / 13 + n * 29 + x / 32)
                }
            }
            return try XCTUnwrap(ctx.makeImage())
        }
        for moving in [0..<280, 120..<400, 0..<400] {
            let first = try pane(moving, offset: 0)
            for amount in [14, 164] {
                let last = try pane(moving, offset: amount)
                XCTAssertEqual(ScrollMatch.scrollingColumns(first, last), moving.count == 400 ? nil : moving)
                XCTAssertEqual(
                    ScrollMatch.compare(
                        ScrollMatch.signature(first), ScrollMatch.signature(last),
                        columns: 48), .shift(amount))
            }
        }
    }
    func testMovingScrollbarAtPaneBoundary() throws {
        func frame(_ offset: Int, neighbour: Bool) throws -> CGImage {
            let w = neighbour ? 500 : 400
            let ctx = try XCTUnwrap(
                CGContext(
                    data: nil, width: w, height: 480, bitsPerComponent: 8, bytesPerRow: w,
                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
            let pixels = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
            for y in 0..<480 {
                for x in 0..<w {
                    if (380..<400).contains(x) {
                        pixels[y * w + x] = (offset..<(offset + 140)).contains(y) ? 110 : 238
                        if (offset..<(offset + 5)).contains(y) { pixels[y * w + x] = 189 }
                    } else {
                        pixels[y * w + x] = UInt8(truncatingIfNeeded: (y + (x < 380 ? offset : 0)) * 17)
                    }
                }
            }
            return try XCTUnwrap(ctx.makeImage())
        }
        for neighbour in [true, false] {
            let first = try frame(0, neighbour: neighbour)
            let second = try frame(60, neighbour: neighbour)
            XCTAssertEqual(ScrollMatch.scrollingColumns(first, second), 0..<380)
        }
    }
    func testTrimAcrossSeams() {
        var edit = Trim(width: 500, height: 1000)
        edit.cuts = [200..<300, 250..<350, 450..<490]
        edit.top = 20
        edit.bottom = 800
        XCTAssertEqual(edit.bands, [20..<200, 350..<450, 490..<800])
        XCTAssertEqual(edit.height, 590)
        XCTAssertEqual(edit.sourceY(180), 350)
        XCTAssertEqual(edit.sourceY(280), 490)
        XCTAssertEqual(edit.sourceY(edit.height), 800)
    }
    func testRestoreOnlyTheChosenSeam() throws {
        var edit = Trim(width: 500, height: 1000)
        edit.top = 20
        edit.bottom = 800
        edit.left = 30
        edit.cuts = [450..<490, 200..<300, 250..<350, 350..<380]
        let restored = try XCTUnwrap(edit.restoringSeam(after: 200))
        XCTAssertEqual(restored.bands, [20..<450, 490..<800])
        XCTAssertEqual(restored.left, 30)
        XCTAssertEqual(restored.restoringSeam(after: 450)?.bands, [20..<800])
        XCTAssertNil(edit.restoringSeam(after: 800))
        XCTAssertNil(edit.restoringSeam(after: 300))
    }

    func testInkRoundtrip() {
        for c in InkColor.allCases + [.sampled(0x123456)] { XCTAssertEqual(InkColor(rawValue: c.rawValue), c) }
    }
    func testWorkbook() throws {
        XCTAssertEqual(Workbook.column(26), "AA")
        XCTAssertEqual(Workbook.column(701), "ZZ")
        let data = Workbook.data([["001", "<&"], ["=1+2", "测试"]])
        let file = TestFiles.directory.appendingPathComponent("\(UUID()).xlsx")
        defer { try? FileManager.default.removeItem(at: file) }
        try data.write(to: file)
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.arguments = ["-tq", file.path]
        try unzip.run()
        unzip.waitUntilExit()
        XCTAssertEqual(unzip.terminationStatus, 0)
        XCTAssertNotNil(data.range(of: Data("&lt;&amp;".utf8)))
        XCTAssertNotNil(data.range(of: Data(">001<".utf8)))
    }
    func testNativeMovie() async throws {
        for (hevc, height, rate) in [(true, 1080, 60), (false, 1080, 60), (true, 1440, 120)] {
            let url = TestFiles.directory.appendingPathComponent("\(UUID()).mp4")
            defer { try? FileManager.default.removeItem(at: url) }
            let profile = VideoProfile(
                width: height * 16 / 9, height: height, resolution: height, rate: rate, refresh: rate, hevc: hevc)
            let sink = try MovieSink(url: url, profile: profile, hevc: hevc, sound: 0) { reason in XCTFail(reason)
            }
            var pausedAt = Date()
            var removed: TimeInterval = 0
            let start = Date()
            for i in 0..<36 {
                if i == 12 {
                    pausedAt = Date()
                    sink.pause(true)
                }
                if i == 24 {
                    removed = Date().timeIntervalSince(pausedAt)
                    sink.pause(false)
                }
                try sink.queue.sync {
                    var image: CVPixelBuffer?
                    let attrs =
                        [kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: String]] as CFDictionary
                    CVPixelBufferCreate(
                        nil, profile.width, profile.height, kCVPixelFormatType_32BGRA, attrs, &image)
                    let pixel = try XCTUnwrap(image)
                    CVPixelBufferLockBaseAddress(pixel, [])
                    let data = CVPixelBufferGetBaseAddress(pixel)!
                    memset(data, 160, CVPixelBufferGetBytesPerRow(pixel) * profile.height)
                    memset(
                        data.advanced(by: i * 10 * CVPixelBufferGetBytesPerRow(pixel)), 75,
                        20 * CVPixelBufferGetBytesPerRow(pixel))
                    CVPixelBufferUnlockBaseAddress(pixel, [])
                    var format: CMVideoFormatDescription?
                    CMVideoFormatDescriptionCreateForImageBuffer(
                        allocator: nil, imageBuffer: pixel, formatDescriptionOut: &format)
                    var timing = CMSampleTimingInfo(
                        duration: CMTime(value: 1, timescale: Int32(rate)),
                        presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid
                    )
                    var sample: CMSampleBuffer?
                    CMSampleBufferCreateReadyWithImageBuffer(
                        allocator: nil, imageBuffer: pixel, formatDescription: try XCTUnwrap(format),
                        sampleTiming: &timing, sampleBufferOut: &sample)
                    sink.append(try XCTUnwrap(sample), type: .screen)
                }
                try await Task.sleep(for: .milliseconds(1000 / rate))
            }
            let expected = Date().timeIntervalSince(start) - removed
            try await sink.finish()
            let asset = AVURLAsset(url: url)
            let tracks = try await asset.loadTracks(withMediaType: .video)
            let track = try XCTUnwrap(tracks.first)
            let dimensions = try await track.load(.naturalSize)
            XCTAssertEqual(dimensions, CGSize(width: profile.width, height: profile.height))
            let duration = try await asset.load(.duration).seconds
            XCTAssertEqual(duration, expected, accuracy: 0.09)
            let actualRange = try await track.load(.timeRange)
            XCTAssertEqual(actualRange.duration.seconds, duration, accuracy: 0.085)
            let reader = try AVAssetReader(asset: asset)
            let frames = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            reader.add(frames)
            XCTAssertTrue(reader.startReading())
            var count = 0
            while frames.copyNextSampleBuffer() != nil { count += 1 }
            XCTAssertGreaterThan(count, 14, "Frames must continue after resume")
            let format = try await track.load(.formatDescriptions)
            XCTAssertEqual(
                CMFormatDescriptionGetMediaSubType(try XCTUnwrap(format.first)),
                hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264)
            print(
                "Synthetic \(height)p target \(rate) fps HEVC=\(hevc), seconds=\(duration), bytes=\(try Data(contentsOf:url).count)"
            )
        }
    }
}

final class TranslationLayoutTests: XCTestCase {
    func testFootnoteDoesNotCoverTheDateAboveIt() throws {
        let date = TranslationBlock(text: "June 2, 2014; 12 years", rect: CGRect(x: 816, y: 57, width: 156, height: 24))
        let note = TranslationBlock(text: "ago[2]", rect: CGRect(x: 810, y: 27, width: 64, height: 45))
        let blocks = TranslationBlock.paragraphs([note, date])
        let fitted = try XCTUnwrap(blocks.first { $0.text == note.text })
        XCTAssertEqual(fitted.rect.height, date.rect.height)
        XCTAssertEqual(fitted.rect.midY, note.rect.midY)
        XCTAssertEqual(TranslationBlock.paragraphs([note]).first?.rect, note.rect)
    }

    func testSlightlyHigherRightHeadingDoesNotComeFirstInTranslationList() {
        func label(_ s: String, x: Int, y: Int) -> TranslationBlock {
            TranslationBlock(text: s, rect: CGRect(x: x, y: y, width: 104, height: 20))
        }
        let blocks = TranslationBlock.paragraphs([
            label("Ticket office", x: 320, y: 202), label("Train station", x: 125, y: 199),
            label("Platform 12", x: 0, y: 188), label("Open daily", x: 320, y: 186)
        ])
        XCTAssertEqual(blocks.map(\.text), ["Train station", "Ticket office", "Platform 12", "Open daily"])
    }

    func testLabelsAndSeparateColumns() {
        func row(_ text: String, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat) -> TranslationBlock {
            TranslationBlock(text: text, rect: CGRect(x: x, y: y, width: w, height: 20))
        }
        let blocks = TranslationBlock.paragraphs([
            row("Heading", 0, 100, 100), row("This sentence wraps", 0, 70, 240),
            row("Another column", 300, 70, 200), row("on two lines.", 0, 42, 110),
            row("with other text.", 300, 42, 140), row("0 forks", 0, 10, 72)
        ])
        XCTAssertEqual(blocks.count, 4)
        XCTAssertTrue(blocks.contains { $0.text == "This sentence wraps on two lines." && $0.rows.count == 2 })
        XCTAssertTrue(blocks.contains { $0.text == "Another column with other text." })
    }

    func testWrappedColumnsCrossSeveralBandBoundariesWithoutSwitchingColumns() {
        var input: [TranslationBlock] = []
        for i in 0..<10 {
            for x in [0, 300] {
                let text = x == 0 ? "First column line" : "Second column line"
                input.append(TranslationBlock(text: text, rect: CGRect(x: x, y: 198 - i * 27, width: 225, height: 20)))
            }
        }
        let output = TranslationBlock.paragraphs(input.reversed())
        XCTAssertEqual(output.count, 2)
        for block in output {
            XCTAssertEqual(block.rows.count, 10)
            XCTAssertEqual(Set(block.rows.map(\.minX)), [block.rect.minX])
            XCTAssertEqual(block.rect.minY, -45)
            XCTAssertEqual(block.rect.maxY, 218)
        }
    }

    func testSplitWordNearBoundaryKeepsMostRecentlyMatchedRow() {
        let rows = [
            TranslationBlock(text: "This first sentence", rect: CGRect(x: 0, y: 49, width: 224, height: 20)),
            TranslationBlock(text: "This second sentence", rect: CGRect(x: 4, y: 51, width: 220, height: 20)),
            TranslationBlock(text: "continues", rect: CGRect(x: 225, y: 49, width: 96, height: 20)),
        ]
        XCTAssertEqual(Set(TranslationBlock.prose(rows).map(\.text)), ["This first sentence", "This second sentence continues"])
    }

    func testZeroRequiresAnAlignedCountColumn() {
        func label(_ text: String, _ x: CGFloat, _ y: CGFloat) -> TranslationBlock {
            TranslationBlock(text: text, rect: CGRect(x: x, y: y, width: 110, height: 26))
        }
        let input = [
            label("O watching", 88, 175), label("5 stars", 89, 116), label("O forks", 87, 58),
            label("O Canada", 88, 0), label("O views", 275, 0), label("O views", 88, -230)
        ]
        XCTAssertEqual(TranslationBlock.paragraphs(input).map(\.text),
                       ["0 watching", "5 stars", "0 forks", "O Canada", "O views", "O views"])
        XCTAssertEqual(TranslationBlock.paragraphs([input[0]]).first?.text, "O watching")
    }

    func testCounters() {
        let count = TranslationBlock(text: "0 watching", rect: .zero)
        XCTAssertEqual(count.preservingCounter(in: "正在观看"), "0 正在观看")
        XCTAssertEqual(count.preservingCounter(in: "有 0 人关注"), "有 0 人关注")
        XCTAssertEqual(TranslationBlock(text: "5 of 10", rect: .zero).preservingCounter(in: "进度"), "进度")
    }

    func testTranslationKeepsBoldHeadingLargerThanAlignedBody() throws {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 160, height: 256, bitsPerComponent: 8,
            bytesPerRow: 640, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 160, height: 256))
        ctx.setFillColor(CGColor(gray: 0, alpha: 1))
        let blocks = (0..<4).map { i -> TranslationBlock in
            let heading = i == 0
            let y = 192 - i * 64
            for x in stride(from: 12, to: 120, by: 14) {
                ctx.fill(CGRect(x: x, y: y + 10, width: heading ? 5 : 3, height: heading ? 39 : 27))
            }
            return TranslationBlock(text: "Tickets", rect: CGRect(x: 8, y: y + 3, width: 120, height: heading ? 53 : 43))
        }
        let image = try XCTUnwrap(ctx.makeImage())
        let result = try XCTUnwrap(TranslationLayout.paint(Array(repeating: "GO", count: 4),
                                                           blocks: blocks, over: image))
        let pixels = try XCTUnwrap(result.dataProvider?.data) as Data
        func inkHeight(_ row: Int) -> Int {
            let start = row * 64 * result.bytesPerRow
            return (0..<64).filter { y in
                let base = start + y * result.bytesPerRow
                return (0..<result.width).contains { x in pixels[base + x * 4] < 128 }
            }.count
        }
        XCTAssertGreaterThan(inkHeight(0), inkHeight(1) + 4)
        XCTAssertEqual(inkHeight(1), inkHeight(3))
    }

    func testRepeatedLabelKeepsItsOwnPositionAndInk() throws {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 160, height: 160, bitsPerComponent: 8,
            bytesPerRow: 640, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        var blocks: [TranslationBlock] = []
        for i in 0..<4 {
            let y = i * 40
            ctx.setFillColor(CGColor(gray: i == 2 ? 0 : 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: y, width: 160, height: 40))
            ctx.setFillColor(CGColor(gray: i == 2 ? 1 : 0, alpha: 1))
            for x in stride(from: 12, to: 120, by: 14) {
                ctx.fill(CGRect(x: x, y: y + 12, width: 7, height: 16))
            }
            blocks.append(TranslationBlock(text: "Departure",
                rect: CGRect(x: 8, y: y + 8, width: 120, height: 24)))
        }
        let image = try XCTUnwrap(ctx.makeImage())
        let output = try XCTUnwrap(TranslationLayout.paint(Array(repeating: "GO", count: 4),
                                                           blocks: blocks, over: image))
        let bytes = try XCTUnwrap(output.dataProvider?.data) as Data
        func row(_ i: Int) -> [UInt8] {
            let start = i * 40 * output.bytesPerRow
            return stride(from: start, to: start + 40 * output.bytesPerRow, by: 4).map { bytes[$0] }
        }
        XCTAssertEqual(row(0), row(2))
        XCTAssertEqual(row(0), row(3))
        XCTAssertTrue(row(0).contains { $0 < 32 })
        XCTAssertTrue(row(1).contains { $0 > 224 })
        let invalid = TranslationBlock(text: "bad", rect: CGRect(x: CGFloat.nan, y: 0, width: 16, height: 16))
        XCTAssertNil(TranslationLayout.paint(["无效"], blocks: [invalid], over: image))
    }

    func testTranslationSamplesInsideTheToolbarWhenTheOCRBoxStraddlesIt() throws {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 240, height: 80, bitsPerComponent: 8,
            bytesPerRow: 960, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(gray: 0.10, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 240, height: 80))
        ctx.setFillColor(CGColor(gray: 0.16, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 24, width: 240, height: 32))
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        for x in stride(from: 20, to: 204, by: 16) {
            ctx.fill(CGRect(x: x, y: 32, width: 6, height: 16))
        }
        let image = try XCTUnwrap(ctx.makeImage())
        let block = TranslationBlock(text: "Reference pages", rect: CGRect(x: 12, y: 22, width: 212, height: 36))
        let translated = try XCTUnwrap(TranslationLayout.paint(["参考"], blocks: [block], over: image))
        let pixels = try XCTUnwrap(translated.dataProvider?.data) as Data
        for y in 32..<48 {
            let row = y * translated.bytesPerRow
            let background = pixels[row..<(row + 4)]
            for x in 94..<224 {
                XCTAssertEqual(pixels[(row + x * 4)..<(row + x * 4 + 4)], background)
            }
        }
    }

    func testTranslationKeepsTheEdgeOfAnAdjacentRadioButton() throws {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 110, height: 48, bitsPerComponent: 8,
            bytesPerRow: 440, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 110, height: 48))
        ctx.setFillColor(CGColor(gray: 0.1, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: 5, y: 14, width: 20, height: 20))
        for x in [32, 43, 54, 65, 76] {
            ctx.fill(CGRect(x: x, y: 16, width: 7, height: 16))
        }
        let image = try XCTUnwrap(ctx.makeImage())
        let block = TranslationBlock(text: "Small", rect: CGRect(x: 22, y: 11, width: 68, height: 26))
        let result = try XCTUnwrap(TranslationLayout.paint(["小"], blocks: [block], over: image))
        let a = try XCTUnwrap(RGBAPixels(image)), b = try XCTUnwrap(RGBAPixels(result))
        XCTAssertNotEqual(a.data, b.data)
        for y in 0..<48 {
            let left = (110*y)..<(110*y + 30)
            XCTAssertEqual(a.data[left], b.data[left])
        }
    }

    func testDarkMenuPixels() throws {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 240, height: 120, bitsPerComponent: 8,
            bytesPerRow: 960, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(srgbRed: 0.05, green: 0.07, blue: 0.09, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 240, height: 120))
        ctx.setFillColor(CGColor(srgbRed: 0.25, green: 0.6, blue: 1, alpha: 1))
        for x in [20, 86, 110, 126, 142, 158] {
            ctx.fill(CGRect(x: x, y: 42, width: 11, height: 20))
        }
        ctx.fill(CGRect(x: 0, y: 12, width: 240, height: 2))
        let image = try XCTUnwrap(ctx.makeImage())
        let blocks = [TranslationBlock(text: "0 forks", rect: CGRect(x: 78, y: 38, width: 93, height: 28))]
        XCTAssertNil(TranslationLayout.paint([], blocks: blocks, over: image))
        let translated = try XCTUnwrap(TranslationLayout.paint(["个分支"], blocks: blocks, over: image))
        let before = try XCTUnwrap(image.dataProvider?.data) as Data
        let after = try XCTUnwrap(translated.dataProvider?.data) as Data
        XCTAssertNotEqual(before, after)
        for y in 0..<120 {
            let a = y * image.bytesPerRow
            let b = y * translated.bytesPerRow
            let length = (54..<82).contains(y) ? 109 * 4 : 240 * 4
            XCTAssertEqual(before[a..<(a+length)], after[b..<(b+length)])
        }
    }

    @MainActor func testPageChangeDiscardsOldTranslation() throws {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 120, height: 120, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try XCTUnwrap(ctx.makeImage())
        let state = MosaicDocumentState()
        state.loadImage(image, fileName: "test.png")
        let first = state.beginTranslationPreview()
        XCTAssertNil(state.renderFinalImage())
        state.updateTranslationPreview(image, id: first)
        XCTAssertTrue(state.renderFinalImage() === image)
        state.maskRevision += 1
        XCTAssertNil(state.translatedPage)
        let second = state.beginTranslationPreview()
        state.updateTranslationPreview(image, id: first)
        XCTAssertNil(state.renderFinalImage())
        state.updateTranslationPreview(image, id: second)
        state.openCapturedImage(image, fileName: "next.png")
        XCTAssertNil(state.translationID)
    }

    func testTableNavigationAndIdentifiers() {
        let start = TableCell(0, 2)
        XCTAssertEqual(start.next(horizontal: true, backwards: false, rows: 2, columns: 3), TableCell(1, 0))
        XCTAssertEqual(start.next(horizontal: false, backwards: false, rows: 2, columns: 3), TableCell(1, 2))
        XCTAssertNil(start.next(horizontal: false, backwards: true, rows: 2, columns: 3))
        XCTAssertEqual(TableCell(1, 2).next(horizontal: false, backwards: true, rows: 2, columns: 3), start)
        XCTAssertEqual(TableCell.alternative(for: "001-IO", candidates: ["001-IO", "001-10"]), "001-10")
        XCTAssertNil(TableCell.alternative(for: "001-IO", candidates: ["001-12", "1-10"]))
        XCTAssertFalse(TableCell.ambiguous("00123"))
    }
}

extension CaptureTests {
    func testCompactTableDoesNotLeaveUnusedColumns() {
        let small = ResultLayout.tableSize(rows: 5, columns: 2, hasNote: false)
        let medium = ResultLayout.tableSize(rows: 5, columns: 3, hasNote: false)
        let large = ResultLayout.tableSize(rows: 100, columns: 20, hasNote: true)
        XCTAssertLessThan(small.width, medium.width)
        XCTAssertLessThan(medium.width, large.width)
        XCTAssertLessThanOrEqual(large.width, 540)
        XCTAssertLessThanOrEqual(large.height, 430)
        XCTAssertEqual(ResultLayout.columnWidth(20, available: large.width), 90)
        for n in 2...5 {
            let available = ResultLayout.tableSize(rows: 2, columns: n, hasNote: false).width - 28
            let width = ResultLayout.columnWidth(n, available: available)
            let remainder = available - 33 - CGFloat(n - 1) * 3 - CGFloat(n) * width
            XCTAssertGreaterThanOrEqual(remainder, 0)
            XCTAssertLessThan(remainder, 8)
        }
    }

    func testResultLayout() {
        XCTAssertFalse(ResultLayout.isTable([["", "Readme"], ["•", "Activity"], ["", "5 stars"]]))
        XCTAssertTrue(ResultLayout.isTable([["名称", "数量"], ["苹果", "2"], ["", ""]]))
        let area = CGRect(x: -1440, y: -120, width: 1440, height: 860)
        let size = CGSize(width: 366, height: 238)
        for x in [-1440, -800, -110] {
            let r = CGRect(x: x, y: 0, width: 100, height: 90)
            let box = ResultLayout.frame(near: r, size: size, within: area)
            XCTAssertTrue(area.contains(box))
            XCTAssertFalse(box.intersects(r))
        }
        let r = CGRect(x: -1390, y: 410, width: 1300, height: 300)
        XCTAssertLessThan(ResultLayout.frame(near: r, size: size, within: area).maxY, r.minY)
    }

    func testScrollWithBrowserChromeAndStickyHeader() {
        func rows(offset: Int) -> [UInt8] {
            var pixels = [UInt8]()
            for y in 0..<720 {
                for x in 0..<48 {
                    let n = y < 208 || x > 37 ? y : y + offset
                    let v = n % 52 < 22 ? 25 : 30 + (n * 7 + x * 31 + n * x) % 210
                    pixels.append(UInt8(v))
                }
            }
            return pixels
        }
        let first = rows(offset: 0)
        for offset in [8, 179, 266] {
            XCTAssertEqual(ScrollMatch.compare(first, rows(offset: offset), columns: 48), .shift(offset))
        }
    }
}

extension CaptureTests {
    func testIconNoiseInLabelColumn() {
        func line(_ text: String, _ x: Int, _ y: Int) -> TranslationBlock {
            TranslationBlock(text: text, rect: CGRect(x: x, y: y, width: 100, height: 26))
        }
        let activity = line("\\ Activity", 54, 180)
        let rows = [line("Readme", 86, 300), line("License", 86, 240), activity,
                    line("5 stars", 86, 120), line("O watching", 86, 60), line("O forks", 86, 0)]
        XCTAssertEqual(TranslationBlock.cleanLabels(rows).map(\.text),
                       ["Readme", "License", "Activity", "5 stars", "0 watching", "0 forks"])
        XCTAssertEqual(TranslationBlock.cleanLabels([activity])[0].text, activity.text)
    }
}

extension TranslationLayoutTests {
    func testTranslationBatchesRestoreCaptionOrderAndDuplicates() async throws {
        let source = (0..<56).map { "Caption \($0)" } + ["O", "Caption 30", "https://example.org", "字"]
        let plan = TranslationPlan(source)
        XCTAssertEqual(plan.batches.map(\.count), [22, 22, 13])
        let result = try await plan.translate { input, _ in
            if input.first == "Caption 0" { try await Task.sleep(for: .milliseconds(25)) }
            return input.map { "译" + $0 }
        }
        XCTAssertEqual(result, source.map { ($0 == "O" || $0.contains("://")) ? $0 : "译" + $0 })
        do {
            _ = try await plan.translate { input, _ in Array(input.dropLast()) }
            XCTFail("Incomplete translations must not displace later captions")
        } catch { }
    }
}

extension TranslationLayoutTests {
    func testTwoStreamsBalancePageAndKeepOriginalIndices() async throws {
        let labels = (0..<70).map { i in
            "Item \(i)" + (i >= 35 && i < 40 ? String(repeating: "x", count: 105) : "")
        }
        let source = labels + [labels[6], "O", "https://example.org"]
        let plan = TranslationPlan(source, prioritizeFirstRows: true)
        XCTAssertEqual(plan.batches.count, 2)
        XCTAssertTrue(plan.batches.allSatisfy { $0.count <= 40 && $0.joined().count <= 1150 })
        XCTAssertEqual(plan.batches.flatMap { $0 }, labels)
        let result = try await plan.translate { lines, _ in lines.map { "译" + $0 } }
        XCTAssertEqual(result, labels.map { "译" + $0 } + ["译" + labels[6], "O", "https://example.org"])
        XCTAssertEqual(TranslationPlan(Array(labels.prefix(6)), prioritizeFirstRows: true).batches.count, 1)
        let dense = (0..<30).map { "\($0)" + String(repeating: "y", count: 111) }
        let many = TranslationPlan(dense, prioritizeFirstRows: true)
        XCTAssertTrue(many.batches.allSatisfy { $0.joined().count <= 1150 })
        XCTAssertEqual(many.batches.flatMap { $0 }, dense)
    }

    func testResponseNumbersAndLineWraps() {
        let text = "【2】二\n下一行\n［1］一\n[4] 重复\n[3] 三\n[4] 四\n[88] 无关"
        XCTAssertEqual(TranslationPlan.numbered(text, count: 5, base: 1), ["一", "二 下一行", "三", nil, nil])
        XCTAssertEqual(TranslationPlan.numbered("[0] 零\n[1] 一", count: 2, base: 0), ["零", "一"])
    }

    @MainActor func testPartialTranslationsAreNeverExportable() throws {
        let ctx = try XCTUnwrap(MosaicRenderer.makeRGBAContext(width: 32, height: 64))
        let image = try XCTUnwrap(ctx.makeImage())
        let state = MosaicDocumentState()
        state.loadImage(image, fileName: "page.png")
        let id = state.beginTranslationPreview()
        state.updateTranslationDraft(image, id: id)
        XCTAssertNotNil(state.displayedTranslation)
        XCTAssertNil(state.translatedPage)
        XCTAssertFalse(state.canShareCurrentPage)
        XCTAssertNil(state.renderFinalImage())
        state.updateTranslationPreview(image, id: id)
        XCTAssertTrue(state.canShareCurrentPage)
        state.endTranslationPreview()
        state.updateTranslationDraft(image, id: id)
        XCTAssertNil(state.displayedTranslation)
    }
}

extension TranslationLayoutTests {
    func testStreamingOnlyPaintsCompletedLinesAndKeepsSlots() async throws {
        actor History {
            var snapshots = [[String]]()
            func record(_ snapshot: [String]) { snapshots.append(snapshot) }
        }
        let history = History()
        let source = ["Hello", "World", "Done"]
        XCTAssertNil(TranslationPlan.completed("[1] 你", count: 3))
        let result = try await TranslationPlan(source).translate(progress: { lines, _, _ in
            await history.record(lines)
        }) { _, receive in
            await receive?(try XCTUnwrap(TranslationPlan.completed("[1] 你好\n[2] 世", count: 3)))
            await receive?(try XCTUnwrap(TranslationPlan.completed("[1] 你好\n[2] 世界\n[", count: 3)))
            return ["你好", "世界", "完成"]
        }
        let partials = await history.snapshots
        XCTAssertEqual(partials, [["你好", "World", "Done"], ["你好", "世界", "Done"]])
        XCTAssertEqual(result, ["你好", "世界", "完成"])
    }
}

extension TranslationLayoutTests {
    func testTranslationLeavesCodeAndSeparateMenuAlone() {
        func row(_ text: String, _ x: Int, _ y: Int) -> TranslationBlock {
            .init(text: text, rect: CGRect(x: x, y: y, width: 80, height: 18))
        }
        let blocks = TranslationBlock.prose([
            row("print", 450, 190), row("def", 85, 162), row("fib (n)", 128, 162),
            row("print", 90, 80), row("end", 155, 82), row("print()", 110, 54),
            row("Drawing a shape", 450, 135), row("C++", 451, 10)
        ])
        XCTAssertEqual(blocks.map(\.text), ["print", "Drawing a shape", "C++"])
    }
    func testOverlappingOCRBoxesKeepWrappedProseAndProductNames() {
        let page = [
            TranslationBlock(text: "Swift", rect: CGRect(x: 401, y: 122, width: 89, height: 37)),
            TranslationBlock(text: "Swift is designed for", rect: CGRect(x: 0, y: 120, width: 243, height: 20)),
            TranslationBlock(text: "readability.", rect: CGRect(x: 2, y: 102, width: 110, height: 21)),
            TranslationBlock(text: "Swift version", rect: CGRect(x: 3, y: 68, width: 119, height: 20)),
            TranslationBlock(text: "Swift examples", rect: CGRect(x: 331, y: 68, width: 140, height: 20)),
            TranslationBlock(text: "An example that wraps", rect: CGRect(x: 4, y: 5, width: 210, height: 22)),
            TranslationBlock(text: "here", rect: CGRect(x: 210, y: 6, width: 49, height: 19)),
        ]
        let blocks = TranslationBlock.prose(page)
        XCTAssertFalse(blocks.contains { $0.text == "Swift" })
        XCTAssertEqual(blocks.first?.text, "Swift is designed for readability.")
        XCTAssertEqual(blocks.first?.rows.count, 2)
        XCTAssertEqual(blocks.last?.text, "An example that wraps here")
        XCTAssertEqual(blocks.count, 4)
    }
}
