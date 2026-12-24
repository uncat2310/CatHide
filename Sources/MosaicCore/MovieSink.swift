@preconcurrency import AVFoundation
import Foundation
import VideoToolbox
@preconcurrency import ScreenCaptureKit

extension VideoProfile {
    public func configure(_ config: SCStreamConfiguration, refresh: Int, window: Bool, pointer: Int, sound: Int) {
        if window {
            // Keep the stream bound to this window across moves and resizes.
            // A smaller backing surface otherwise leaves most of the movie blank.
            config.captureResolution = .best
            config.scalesToFit = true
            config.preservesAspectRatio = true
        }
        config.width = width
        config.height = height
        // Capture fast enough to cover refresh rates that do not divide evenly
        // by the output rate. MovieSink selects at most one frame per output slot.
        let captureRate = min(max(refresh, fps), min(180, fps * 3 / 2))
        config.minimumFrameInterval = CMTime(value: 1, timescale: Int32(captureRate))
        config.pixelFormat =
            pointer == 2 ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.queueDepth = 5
        config.showsCursor = pointer > 0
        config.capturesAudio = sound & 1 != 0
        config.sampleRate = 48000
        config.channelCount = 2
        if #available(macOS 15, *) {
            config.captureMicrophone = sound & 2 != 0
            config.showMouseClicks = pointer == 2 && !window
        }
    }
}

/// Match one real frame to one presentation time. Leave holes when the
/// window is idle. Capture delivery can jitter around the nominal refresh,
/// so tolerate a late arrival without moving the clock for future frames.
enum VideoCadence {
    static func slot(elapsed: CMTime, rate: Int, after last: Int) -> Int? {
        let phase = elapsed.seconds * Double(rate)
        guard rate > 0, phase.isFinite, phase >= 0, phase < Double(Int.max / 2) else { return nil }
        // A 120 fps slot is just 8.33 ms. Allow a 5 ms lead, and keep the
        // current slot available until its end. Rounding up a late arrival
        // here unnecessarily drops real frames on high-refresh displays.
        let fast = rate == 120
        guard phase >= Double(last + 1) - (fast ? 0.60 : 0.53) else { return nil }
        return max(last + 1, fast ? Int(phase.nextUp) : Int(phase + 0.18))
    }
}

// All writer state and samples are serialized on this queue, including pause boundaries.
public final class MovieSink: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    public let queue = DispatchQueue(label: "CatHide.video", qos: .userInitiated)
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let pixels: AVAssetWriterInputPixelBufferAdaptor
    private let rate: Int
    private var latest: CVPixelBuffer?
    private var lastPTS = CMTime.invalid
    private var lastSourcePTS = CMTime.invalid
    private var lastSlot = -1
    private var received = 0, written = 0, blocked = 0
    private var audio: AVAssetWriterInput?
    private let mixer: RecordingAudio?
    private var pauseTime: CMTime?
    private var resumeTime: CMTime?
    private var skipped = CMTime.zero
    private var origin: CMTime?
    private var ended = false
    private var suspended = false
    private let interrupted: @Sendable (String) -> Void

    public init(
        url: URL, profile: VideoProfile, hevc: Bool, sound: Int, interrupted: @escaping @Sendable (String) -> Void
    ) throws {
        self.interrupted = interrupted
        mixer = sound == 3 ? RecordingAudio() : nil
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.directoryForTemporaryFiles = url.deletingLastPathComponent()
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: profile.bitrate,
            AVVideoExpectedSourceFrameRateKey: profile.fps,
            AVVideoMaxKeyFrameIntervalKey: profile.fps * 2,
        ]
        var settings: [String: Any] = [
            AVVideoCodecKey: hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: profile.width, AVVideoHeightKey: profile.height,
            AVVideoCompressionPropertiesKey: compression,
        ]
        if hevc {
            // Allow short bursts for detailed keyframes, but constrain the
            // rolling two-second average to 1.5× target (byte count, seconds).
            compression[kVTCompressionPropertyKey_DataRateLimits as String] = [profile.bitrate * 3 / 8, 2]
            let bounded = settings.merging([AVVideoCompressionPropertiesKey: compression]) { _, new in new }
            if writer.canApply(outputSettings: bounded, forMediaType: .video) { settings = bounded }
        }
        video = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        rate = profile.fps
        video.mediaTimeScale = 60000
        pixels = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: nil)
        super.init()
        video.expectsMediaDataInRealTime = true
        guard writer.canAdd(video) else { throw failure }
        writer.add(video)
        if sound != 0 {
            let input = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000,
                    AVNumberOfChannelsKey: sound == 2 ? 1 : 2, AVEncoderBitRateKey: 96000,
                ])
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else { throw failure }
            writer.add(input)
            audio = input
        }
        guard writer.startWriting() else { throw failure }
    }

    private var failure: Error {
        writer.error
            ?? NSError(
                domain: "CatHide.Video", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法写入视频，请检查保存位置或降低画质"])
    }
    private var now: CMTime { CMClockGetTime(CMClockGetHostTimeClock()) }
    /// The capture panel and file use one clock. No time elapses before
    /// the first usable frame, and a user pause excludes both audio and video.
    public func progress() async -> (seconds: Int?, suspended: Bool) {
        await withCheckedContinuation { reply in
            queue.async { [self] in
                let seconds = origin.map { max(0, Int(((pauseTime ?? now) - skipped - $0).seconds)) }
                reply.resume(returning: (seconds, suspended))
            }
        }
    }

    public func pause(_ enabled: Bool) {
        queue.async { [self] in
            guard !ended, enabled != (pauseTime != nil) else { return }
            if enabled {
                pauseTime = now
            } else if let start = pauseTime {
                let restart = now
                skipped = skipped + (restart - start)
                pauseTime = nil
                resumeTime = restart
            }
        }
    }
    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        interrupted(error.localizedDescription)
    }
    public func stream(
        _ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType
    ) {
        if type == .screen {
            guard
                let meta = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                    as? [[SCStreamFrameInfo: Any]],
                let status = meta.first?[.status] as? Int
            else { return }
            if status == SCFrameStatus.blank.rawValue || status == SCFrameStatus.suspended.rawValue {
                suspended = true
                return
            }
            guard status == SCFrameStatus.complete.rawValue else { return }
            suspended = false
        }
        append(sample, type: type)
    }

    func append(_ sample: CMSampleBuffer, type: SCStreamOutputType) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !ended, pauseTime == nil, sample.isValid, sample.dataReadiness == .ready,
              sample.presentationTimeStamp.isNumeric else { return }
        if let resumeTime, sample.presentationTimeStamp < resumeTime { return }
        let input: AVAssetWriterInput
        if type == .screen {
            guard sample.imageBuffer != nil else { return }
            input = video
        } else {
            guard let audio else { return }
            input = audio
        }
        let pts = sample.presentationTimeStamp - skipped
        if origin == nil {
            guard type == .screen else { return }
            writer.startSession(atSourceTime: pts)
            origin = pts
        }
        if writer.status == .failed {
            ended = true
            interrupted(failure.localizedDescription)
            return
        }
        guard let origin, pts >= origin else { return }
        if type == .screen, let pixel = sample.imageBuffer {
            received += 1
            guard !lastSourcePTS.isValid || pts > lastSourcePTS,
                  let slot = VideoCadence.slot(elapsed: pts - origin, rate: rate, after: lastSlot) else { return }
            let timestamp = origin + CMTime(value: Int64(slot), timescale: CMTimeScale(rate))
            guard input.isReadyForMoreMediaData else {
                blocked += 1
                return
            }
            // Give the encoder the adjusted PTS directly. ScreenCaptureKit sample
            // attachments can otherwise carry the pre-pause output timestamp.
            guard pixels.append(pixel, withPresentationTime: timestamp) else {
                ended = true
                interrupted(failure.localizedDescription)
                return
            }
            lastSlot = slot
            lastSourcePTS = pts
            lastPTS = timestamp
            latest = pixel
            written += 1
            return
        }
        if let mixer {
            do {
                try mixer.append(sample, microphone: type != .audio, time: pts, origin: origin, to: input)
            } catch {
                ended = true
                interrupted(error.localizedDescription)
            }
            return
        }
        guard input.isReadyForMoreMediaData else { return }
        var buffer = sample
        if skipped > .zero {
            var info = CMSampleTimingInfo()
            guard CMSampleBufferGetSampleTimingInfo(sample, at: 0, timingInfoOut: &info) == noErr else { return }
            info.presentationTimeStamp = pts
            var copy: CMSampleBuffer?
            guard
                CMSampleBufferCreateCopyWithNewTiming(
                    allocator: nil, sampleBuffer: sample, sampleTimingEntryCount: 1, sampleTimingArray: &info,
                    sampleBufferOut: &copy) == noErr, let copy
            else { return }
            buffer = copy
        }
        if !input.append(buffer) {
            ended = true
            interrupted(failure.localizedDescription)
        }
    }

    @discardableResult
    public func finish() async throws -> String? {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String?, Error>) in
            queue.async { [self] in
                ended = true
                guard let origin, lastPTS.isValid, writer.status == .writing else {
                    let issue = writer.error ?? (origin == nil ?
                        NSError(domain: "CatHide.Video", code: 2,
                                userInfo: [NSLocalizedDescriptionKey: "未收到画面，请恢复窗口或解锁屏幕后重试"]) : failure)
                    if writer.status == .writing { writer.cancelWriting() }
                    continuation.resume(throwing: issue)
                    return
                }
                let end = max((pauseTime ?? now) - skipped, lastPTS + CMTime(value: 1, timescale: 60000))
                // A static screen stops producing frames. Extend its final still,
                // without manufacturing an entire sequence of duplicate frames.
                let period = CMTime(value: 1, timescale: Int32(rate))
                if let latest, lastPTS.isValid, end - lastPTS > period + period, video.isReadyForMoreMediaData {
                    _ = pixels.append(latest, withPresentationTime: end - period)
                }
                latest = nil
                if ProcessInfo.processInfo.environment["CATHIDE_FRAME_STATS"] == "1" {
                    let report =
                        "capture=\(received) accepted=\(written) busy=\(blocked) duration=\((end-origin).seconds)\n"
                    FileHandle.standardError.write(Data(report.utf8))
                }
                finalize(end: end, continuation: continuation)
            }
        }
    }

    private func finalize(end: CMTime, retries: Int = 100, continuation: CheckedContinuation<String?, Error>) {
        var audioError: String?
        if let mixer, let audio, let origin, writer.status == .writing {
            do {
                try mixer.drain(origin: origin, to: audio, final: true)
                if mixer.pending {
                    if retries > 0 {
                        queue.asyncAfter(deadline: .now() + .milliseconds(10)) { [self] in
                            finalize(end: end, retries: retries - 1, continuation: continuation)
                        }
                        return
                    }
                    audioError = "末尾音频未写完，视频已保存"
                }
            } catch { audioError = error.localizedDescription }
        }
        guard writer.status == .writing else {
            continuation.resume(throwing: failure)
            return
        }
        let warning = audioError
        writer.endSession(atSourceTime: end)
        video.markAsFinished()
        audio?.markAsFinished()
        writer.finishWriting { [self] in
            if writer.status == .completed {
                continuation.resume(returning: warning)
            } else {
                continuation.resume(throwing: failure)
            }
        }
    }
}
