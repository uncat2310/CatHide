@preconcurrency import AVFoundation
import Foundation

/// One fixed-size timeline shared by the system output and the microphone.
/// All access, including end-of-stream draining, is on MovieSink.queue.
final class RecordingAudio {
    private static let rate: CMTimeScale = 48000
    private static let mask = 65535
    private static let latency = Int(rate) / 5
    private let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 2)!
    private var converters: [Int: AVAudioConverter] = [:]
    private var ring = [SIMD2<Float>](repeating: .zero, count: mask + 1)
    private var read = 0, high = 0
    private var ends = [0, 0]
    private lazy var output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024)!
    private var frameIndex: Int { max(min(ends[0], ends[1]), high - Self.latency) }

    private enum Fault: LocalizedError {
        case format, overflow, write
        var errorDescription: String? {
            switch self {
            case .format: "无法读取音频格式"
            case .overflow: "音频写入速度不足"
            case .write: "无法写入录音"
            }
        }
    }

    private func stereo(_ sample: CMSampleBuffer, source: Int) throws -> AVAudioPCMBuffer {
        let count = sample.numSamples
        guard let desc = sample.formatDescription, (1...32768).contains(count),
              CMFormatDescriptionGetMediaSubType(desc) == kAudioFormatLinearPCM else { throw Fault.format }
        let original = AVAudioFormat(cmAudioFormatDescription: desc)
        guard (8000...384000).contains(original.sampleRate),
              let input = AVAudioPCMBuffer(pcmFormat: original, frameCapacity: AVAudioFrameCount(count))
        else { throw Fault.format }
        input.frameLength = input.frameCapacity
        try sample.copyPCMData(fromRange: 0..<count, into: input.mutableAudioBufferList)
        if original == format { return input }
        if converters[source]?.inputFormat != original {
            guard let new = AVAudioConverter(from: original, to: format) else { throw Fault.format }
            if original.channelCount == 1 { new.channelMap = [0, 0] }
            new.primeMethod = .none
            converters[source] = new
        }
        let capacity = AVAudioFrameCount(ceil(Double(count) * format.sampleRate / original.sampleRate)) + 64
        guard let converter = converters[source], let result = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity)
        else { throw Fault.format }
        var error: NSError?, sent = false
        let status = converter.convert(to: result, error: &error) { _, state in
            if sent { state.pointee = .noDataNow; return nil }
            sent = true
            state.pointee = .haveData
            return input
        }
        if let error { throw error }
        guard status != .error else { throw Fault.format }
        return result
    }

    func append(_ sample: CMSampleBuffer, microphone: Bool, time: CMTime,
                origin: CMTime, to input: AVAssetWriterInput) throws {
        let source = microphone ? 1 : 0
        let pcm = try stereo(sample, source: source)
        guard let data = pcm.floatChannelData else { throw Fault.format }
        let n = Int(pcm.frameLength)
        guard n > 0 else { return }
        let stamp = (time - origin).convertScale(Self.rate, method: .roundHalfAwayFromZero)
        guard stamp.isNumeric, stamp.value >= 0, stamp.value < Int64.max - Int64(n) else { throw Fault.format }
        let position = Int(stamp.value)
        // Keep fractions of a sample and resampling jitter from inserting gaps.
        let start = abs(position - ends[source]) <= 2 ? ends[source] : position
        let begin = max(read, ends[source], start)
        guard begin < start + n else { return }
        if start + n - read > ring.count {
            try drain(origin: origin, to: input, final: true)
            if high == read { read = max(read, start - Self.latency); high = read }
            guard start + n - read <= ring.count else { throw Fault.overflow }
        }
        for frame in max(begin, read)..<(start + n) {
            let i = frame - start
            ring[frame & Self.mask] += SIMD2(data[0][i], data[1][i]) * 0.8
        }
        ends[source] = start + n
        high = max(high, ends[source])
        try drain(origin: origin, to: input)
    }

    func drain(origin: CMTime, to input: AVAssetWriterInput, final: Bool = false) throws {
        let limit = final ? high : frameIndex
        while read < limit && input.isReadyForMoreMediaData {
            let count = min(Int(output.frameCapacity), limit - read)
            if !final && count < output.frameCapacity { return }
            output.frameLength = AVAudioFrameCount(count)
            let channels = output.floatChannelData!
            for i in 0..<count {
                let index = (read + i) & Self.mask
                let value = ring[index]
                channels[0][i] = max(-1, min(1, value.x))
                channels[1][i] = max(-1, min(1, value.y))
                ring[index] = .zero
            }
            let time = origin + CMTime(value: Int64(read), timescale: Self.rate)
            let packet = try Self.packet(output, at: time)
            guard input.append(packet) else { throw Fault.write }
            read += count
        }
    }

    var pending: Bool { read < high }

    static func packet(_ buffer: AVAudioPCMBuffer, at time: CMTime) throws -> CMSampleBuffer {
        var sample: CMSampleBuffer?
        let status = CMAudioSampleBufferCreateWithPacketDescriptions(
            allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil,
            formatDescription: buffer.format.formatDescription, sampleCount: Int(buffer.frameLength),
            presentationTimeStamp: time, packetDescriptions: nil, sampleBufferOut: &sample)
        guard status == noErr, let sample else { throw Fault.format }
        try sample.setDataBuffer(fromAudioBufferList: buffer.audioBufferList)
        try sample.makeDataReady()
        return sample
    }
}
