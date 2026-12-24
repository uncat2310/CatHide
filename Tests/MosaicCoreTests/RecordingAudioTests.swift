@preconcurrency import AVFoundation
@preconcurrency import ScreenCaptureKit
import XCTest
@testable import MosaicCore

final class RecordingAudioTests: XCTestCase {
    func testHighRateKeepsRealFramesAcrossUnevenDelivery() {
        // Two bursts straddle the 8.33 ms grid. A genuine gap must stay a gap.
        let arrival = [0, 3500, 9100, 24200, 29700, 33350, 95000, 100000, 100300]
        var last = -1
        let kept: [Int] = arrival.compactMap { us in
            let time = CMTime(value: Int64(us), timescale: 1_000_000)
            guard let slot = VideoCadence.slot(elapsed: time, rate: 120, after: last) else { return nil }
            XCTAssertGreaterThan(slot, last)
            XCTAssertLessThan(abs(Double(slot) / 120 - time.seconds), 1.0 / 120)
            last = slot
            return slot
        }
        XCTAssertEqual(kept, [0, 1, 2, 3, 4, 11, 12])
        XCTAssertNil(VideoCadence.slot(elapsed: .zero, rate: 0, after: -1))
    }

    func testCadenceHandlesJitterAndMinimizeWithoutDuplicatingFrames() throws {
        var slot = -1
        for i in 0..<1800 {
            let jitter = i % 4 == 1 ? 0.0009 : 0
            let time = CMTime(seconds: Double(i) / 180 + jitter, preferredTimescale: 60000)
            if let next = VideoCadence.slot(elapsed: time, rate: 120, after: slot) {
                XCTAssertEqual(next, slot + 1)
                slot = next
            }
        }
        XCTAssertEqual(slot, 1199)
        let resume = CMTime(seconds: 12, preferredTimescale: 60000)
        XCTAssertEqual(VideoCadence.slot(elapsed: resume, rate: 120, after: slot), 1440)
        XCTAssertNil(VideoCadence.slot(elapsed: resume, rate: 120, after: 1440))
        XCTAssertNil(VideoCadence.slot(elapsed: .indefinite, rate: 120, after: 1440))
    }

    func testWindowStreamFitsChangingBackingResolution() {
        let profile = VideoProfile(width: 3840, height: 2160, resolution: 1440, rate: 120, refresh: 180, hevc: true)
        let config = SCStreamConfiguration()
        profile.configure(config, refresh: 180, window: true, pointer: 1, sound: 0)
        XCTAssertTrue(config.scalesToFit)
        XCTAssertTrue(config.preservesAspectRatio)
        XCTAssertEqual(config.width, 2560)
        XCTAssertEqual(config.height, 1440)
        XCTAssertEqual(config.minimumFrameInterval.seconds, 1 / 180.0, accuracy: 0.00001)
        XCTAssertEqual(config.pixelFormat, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        XCTAssertFalse(config.capturesAudio)
    }

    func testNoVideoDoesNotClaimAnExportOrStartClock() async throws {
        let url = TestFiles.directory.appendingPathComponent("\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let profile = VideoProfile(width: 320, height: 240, resolution: 1080, rate: 60, refresh: 60, hevc: true)
        let sink = try MovieSink(url: url, profile: profile, hevc: true, sound: 0) { _ in XCTFail() }
        let progress = await sink.progress()
        XCTAssertNil(progress.seconds)
        do {
            _ = try await sink.finish()
            XCTFail("A movie without a frame must not be reported as saved")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("未收到画面"))
        }
    }

    private static func signal(_ frequencies: [Double], rate: Int, index: Int, at time: CMTime) throws -> CMSampleBuffer {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: Double(rate),
                                                 channels: AVAudioChannelCount(frequencies.count)))
        let n = rate / 100
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)))
        pcm.frameLength = pcm.frameCapacity
        for (channel, frequency) in frequencies.enumerated() {
            for i in 0..<n {
                let phase = Double(n * index + i) * (2 * .pi * frequency / Double(rate))
                pcm.floatChannelData![channel][i] = 0.26 * Float(sin(phase))
            }
        }
        return try RecordingAudio.packet(pcm, at: time)
    }

    private static func video(at time: CMTime) throws -> CMSampleBuffer {
        var image: CVPixelBuffer?
        CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_32BGRA, nil, &image)
        let pixel = try XCTUnwrap(image)
        CVPixelBufferLockBaseAddress(pixel, [])
        memset(CVPixelBufferGetBaseAddress(pixel), 0, CVPixelBufferGetDataSize(pixel))
        CVPixelBufferUnlockBaseAddress(pixel, [])
        let description = try CMVideoFormatDescription(imageBuffer: pixel)
        return try CMSampleBuffer(imageBuffer: pixel, formatDescription: description, sampleTiming:
            CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30), presentationTimeStamp: time, decodeTimeStamp: .invalid))
    }

    private static func decode(_ asset: AVAsset, _ track: AVAssetTrack) throws -> [[Float]] {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: true, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2
        ])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var channels = [[Float](), [Float]()]
        while let sample = output.copyNextSampleBuffer() {
            let format = AVAudioFormat(cmAudioFormatDescription: try XCTUnwrap(sample.formatDescription))
            XCTAssertEqual(format.channelCount, 2)
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sample.numSamples)))
            pcm.frameLength = pcm.frameCapacity
            try sample.copyPCMData(fromRange: 0..<sample.numSamples, into: pcm.mutableAudioBufferList)
            for i in 0..<2 {
                channels[i] += UnsafeBufferPointer(start: pcm.floatChannelData![i], count: sample.numSamples)
            }
        }
        XCTAssertEqual(reader.status, .completed)
        return channels
    }

    private func magnitude(_ samples: [Float], _ frequency: Double, at start: Int) -> Double {
        guard samples.count >= start + 4800 else { return 0 }
        var r = 0.0, i = 0.0
        for index in 0..<4800 {
            let angle = Double(index) * (2 * .pi * frequency / 48000)
            let value = Double(samples[start + index])
            r += value * cos(angle)
            i += value * sin(angle)
        }
        return hypot(r, i) / 2400
    }

    @available(macOS 15.0, *)
    func testMixInOneFileWithMissingSourceAndResampling() async throws {
        let url = TestFiles.directory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let profile = VideoProfile(width: 320, height: 240, resolution: 1080, rate: 30, refresh: 60, hevc: true)
        let sink = try MovieSink(url: url, profile: profile, hevc: true, sound: 3) { XCTFail($0) }
        try sink.queue.sync {
            let origin = CMClockGetTime(CMClockGetHostTimeClock()) - CMTime(value: 16, timescale: 10)
            for i in 0..<160 {
                let time = origin + CMTime(value: Int64(i), timescale: 100)
                if i % 5 == 0 { sink.append(try Self.video(at: time), type: .screen) }
                sink.append(try Self.signal([440, 660], rate: 48000, index: i, at: time), type: .audio)
                if i >= 40 && i < 130 {
                    sink.append(try Self.signal([880], rate: 44100, index: i, at: time), type: .microphone)
                }
            }
        }
        try await sink.finish()
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(tracks.count, 1)
        let track = try XCTUnwrap(tracks.first)
        let audio = try await track.load(.timeRange)
        XCTAssertEqual(audio.duration.seconds, 1.6, accuracy: 0.055)
        let result = try Self.decode(asset, track)
        for c in 0...1 {
            for time in [4800, 36000, 68000] {
                let left = magnitude(result[c], 440, at: time)
                let right = magnitude(result[c], 660, at: time)
                let microphone = magnitude(result[c], 880, at: time)
                XCTAssertGreaterThan(c == 0 ? left : right, 0.13)
                XCTAssertLessThan(c == 0 ? right : left, 0.05)
                if time == 36000 { XCTAssertGreaterThan(microphone, 0.13) }
                else { XCTAssertLessThan(microphone, 0.04) }
            }
        }
    }
}
