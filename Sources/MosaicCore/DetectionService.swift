import CoreGraphics
import CryptoKit
import Darwin
import Foundation

/// All three local recognition modes share one disposable worker. Running
/// them in order bounds memory and avoids loading the same models twice.
public final class DetectionService: @unchecked Sendable {
    public static let shared = DetectionService()
    public static let helperName = "CatHideOCR"

    private let queue = DispatchQueue(label: "CatHide.detection", qos: .userInitiated)
    private var process: Process?
    private var toHelper: FileHandle?
    private var fromHelper: FileHandle?
    private var pendingRelease: DispatchWorkItem?

    private init() {
        // A helper that has gone away must not take the app down with SIGPIPE on write.
        signal(SIGPIPE, SIG_IGN)
    }

    private var helperURL: URL? {
        guard let dir = Bundle.main.executableURL?.deletingLastPathComponent() else { return nil }
        let url = dir.appendingPathComponent(Self.helperName)
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    /// Whether the helper is running right now (for tests and diagnostics).
    public var isHelperRunning: Bool { queue.sync { process?.isRunning == true } }

    /// Ends the helper after `seconds` unless something needs it again before then.
    public func releaseLater(after seconds: TimeInterval) {
        queue.async { [weak self] in
            guard let self else { return }
            self.cancelRelease()
            let work = DispatchWorkItem { [weak self] in self?.stopHelper() }
            self.pendingRelease = work
            self.queue.asyncAfter(deadline: .now() + seconds, execute: work)
        }
    }

    public func detect(in image: CGImage) async throws -> [PrivacySuggestion] {
        try await scan(image, job: .privacy).masks
    }

    public func read(_ image: CGImage, table: Bool) async throws -> RecognizedPage {
        try await scan(image, job: table ? .reading : .translation)
    }

    private func scan(_ image: CGImage, job: OCRJob) async throws -> RecognizedPage {
        let cancelled = Cancellation()
        defer { releaseLater(after: 45) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    self.cancelRelease()
                    do {
                        var tileIndex = 0
                        let page = try RecognizedPage.scan(image, job: job) { tile, operation in
                            try cancelled.check()
                            defer { tileIndex += 1 }
                            return try self.scanTile(tile, job: operation, index: tileIndex)
                        }
                        try cancelled.check()
                        continuation.resume(returning: page)
                    } catch { continuation.resume(throwing: error) }
                }
            }
        } onCancel: { cancelled.cancel() }
    }

    private final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        func cancel() { lock.withLock { cancelled = true } }
        func check() throws {
            if lock.withLock({ cancelled }) { throw CancellationError() }
        }
    }

    private func scanTile(_ image: CGImage, job: OCRJob, index: Int) throws -> RecognizedPage {
        guard runningHelper() != nil, let toHelper, let fromHelper else {
            return try RecognizedPage.local(image, job: job)
        }
        do {
            let request = try OCRWire.request(for: image, job: job, tileIndex: index)
            try toHelper.write(contentsOf: request)
            guard let reply = OCRWire.readResponse(from: fromHelper) else { throw CocoaError(.fileReadCorruptFile) }
            return reply
        } catch {
            stopHelper()
            throw error
        }
    }

    private func runningHelper() -> Process? {
        if let process {
            if process.isRunning { return process }
            stopHelper()
        }
        guard let url = helperURL else { return nil }
        let p = Process()
        p.executableURL = url
        let input = Pipe(), output = Pipe()
        p.standardInput = input
        p.standardOutput = output
        p.standardError = FileHandle.nullDevice
        p.qualityOfService = .userInitiated
        do {
            try p.run()
        } catch {
            return nil
        }
        process = p
        toHelper = input.fileHandleForWriting
        fromHelper = output.fileHandleForReading
        return p
    }

    private func stopHelper() {
        pendingRelease = nil
        RecognizedPage.release()
        // Closing its input makes the helper exit by itself; terminate is the backstop.
        try? toHelper?.close()
        if let process, process.isRunning { process.terminate() }
        process = nil
        toHelper = nil
        fromHelper = nil
    }

    private func cancelRelease() {
        pendingRelease?.cancel()
        pendingRelease = nil
    }
}

/// Fixed-size, versioned header followed by one bounded RGBA8 tile.
/// The pipe is private to the app and worker. No images are written to disk.
public enum OCRWire {
    private static let magic: UInt32 = 0x43415432
    private static let header = 16
    private static let limit = 2400
    // High byte of the job word. Larger pages still run in full, uncached
    // after this prefix. A single tile retains the original wire format.
    // 32 small entries cover tall screenshots such as a 720 × 18,040 page
    // (15 tiles). The glyph and reply budgets below apply to the whole page.
    static let cacheSlots = 32

    public static func request(for image: CGImage, job: OCRJob = .privacy, tileIndex: Int = 0) throws -> Data {
        let w = image.width, h = image.height
        guard (1...limit).contains(w), (1...limit).contains(h) else { throw CocoaError(.fileReadTooLarge) }
        var data = Data(count: header + w * h * 4)
        try data.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            let slot = UInt32(clamping: min(tileIndex, cacheSlots))
            for (i, word) in [magic, job.rawValue | (slot << 24), UInt32(w), UInt32(h)].enumerated() {
                raw.storeBytes(of: word.littleEndian, toByteOffset: 4 * i, as: UInt32.self)
            }
            guard let base = raw.baseAddress,
                  let ctx = CGContext(data: base + header, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { throw CocoaError(.fileReadUnknown) }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return data
    }

    private static func readTile(from handle: FileHandle) -> (image: CGImage, job: OCRJob, pixels: Data, slot: Int)? {
        guard let data = readExactly(header, from: handle), value(data, 0) == magic else { return nil }
        let word = value(data, 4), slot = Int(word >> 24)
        guard slot <= cacheSlots, let job = OCRJob(rawValue: word & 0x00ff_ffff) else { return nil }
        let w = Int(value(data, 8)), h = Int(value(data, 12))
        guard (1...limit).contains(w), (1...limit).contains(h),
              let pixels = readExactly(w * h * 4, from: handle),
              let provider = CGDataProvider(data: pixels as CFData),
              let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return nil }
        return (image, job, pixels, slot)
    }

    public static func readRequest(from handle: FileHandle) -> (image: CGImage, job: OCRJob)? {
        guard let tile = readTile(from: handle) else { return nil }
        return (tile.image, tile.job)
    }

    /// Owned by the disposable helper. Share one bounded budget across the
    /// last page's tiles, with no saved pixels or files.
    public struct Worker {
        private struct Identity: Equatable {
            let width, height: Int
            let digest: SHA256.Digest
        }
        private struct Entry {
            let key: Identity
            var lines: [OCRRun]?
            var glyphs = 0
            var replies: [OCRJob: Data] = [:]
        }
        private var entries: [Entry] = []

        public init() {}

        public mutating func readAnswer(from handle: FileHandle) throws -> Data? {
            guard let (image, job, pixels, slot) = readTile(from: handle) else { return nil }
            guard slot < cacheSlots, slot <= entries.count else { return try OCRWire.answer((image, job)) }
            // All wire images have the same RGBA8 format and color space.
            let key = Identity(width: image.width, height: image.height, digest: SHA256.hash(data: pixels))
            if slot == entries.count || entries[slot].key != key {
                entries.removeSubrange(slot...)
                entries.append(Entry(key: key))
            } else if let answer = entries[slot].replies[job] {
                return answer
            }
            let runs = try entries[slot].lines ?? RecognizedPage.recognize(image)
            if entries[slot].lines == nil, entries.reduce(runs.count, { $0 + ($1.lines?.count ?? 0) }) <= 512 {
                let glyphs = runs.reduce(0) { $0 + $1.glyphs.count }
                if entries.reduce(glyphs, { $0 + $1.glyphs }) <= 16_384 {
                    entries[slot].lines = runs
                    entries[slot].glyphs = glyphs
                }
            }
            let answer = try response(RecognizedPage.assemble(image, job: job, runs: runs))
            if entries.reduce(answer.count, { $0 + ($1.replies[job]?.count ?? 0) }) <= 256 * 1024 {
                entries[slot].replies[job] = answer
            }
            return answer
        }
    }

    public static func answer(_ request: (image: CGImage, job: OCRJob)) throws -> Data {
        try response(RecognizedPage.local(request.image, job: request.job))
    }

    public static func response(_ page: RecognizedPage) throws -> Data {
        let json = try JSONEncoder().encode(page)
        guard json.count <= 16 << 20 else { throw CocoaError(.fileReadTooLarge) }
        var data = withUnsafeBytes(of: UInt32(json.count).littleEndian) { Data($0) }
        data.append(json)
        return data
    }

    public static func readResponse(from handle: FileHandle) -> RecognizedPage? {
        guard let header = readExactly(4, from: handle) else { return nil }
        let count = Int(value(header, 0))
        guard count > 0, count <= 16 << 20, let json = readExactly(count, from: handle) else { return nil }
        return try? JSONDecoder().decode(RecognizedPage.self, from: json)
    }

    private static func value(_ data: Data, _ offset: Int) -> UInt32 {
        data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    }

    private static func readExactly(_ count: Int, from handle: FileHandle) -> Data? {
        var data = Data(count: count)
        let readAll = data.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) -> Bool in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < count {
                let n = Darwin.read(handle.fileDescriptor, base + offset, count - offset)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { return false }
                offset += n
            }
            return true
        }
        return readAll ? data : nil
    }
}
