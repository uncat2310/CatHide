import CoreGraphics
import Foundation

/// Runs 自动识别 in a small helper process (CatHideOCR) instead of in the app.
///
/// Vision keeps its text model (~80 MB) in whatever process used it, and there is no way to
/// unload it. In a helper, the model stays warm while you work, and ending the helper hands
/// all of it back: `releaseLater` does that a few minutes after the window is closed. Without
/// the helper (tests, `swift run`) everything runs in-process as before, with the same results.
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

    /// Starts the helper (it loads the model at once) and cancels a pending release.
    public func warmUp() {
        queue.async {
            self.cancelRelease()
            if self.helperURL != nil {
                _ = self.runningHelper()
            } else {
                SensitiveDetector.warmUp()
            }
        }
    }

    /// Ends the helper after `seconds` unless something needs it again before then.
    public func releaseLater(after seconds: TimeInterval) {
        queue.async {
            self.cancelRelease()
            let work = DispatchWorkItem { [weak self] in self?.stopHelper() }
            self.pendingRelease = work
            self.queue.asyncAfter(deadline: .now() + seconds, execute: work)
        }
    }

    public func detect(in image: CGImage) async throws -> [PrivacySuggestion] {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try self.detectNow(image))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - On the queue

    private func detectNow(_ image: CGImage) throws -> [PrivacySuggestion] {
        cancelRelease()
        guard helperURL != nil, runningHelper() != nil, let toHelper, let fromHelper else {
            return try SensitiveDetector.detect(in: image)
        }
        do {
            try toHelper.write(contentsOf: OCRWire.request(for: image))
            guard let found = OCRWire.readResponse(from: fromHelper) else { throw CocoaError(.fileReadCorruptFile) }
            return found
        } catch {
            // The helper died or answered nonsense: drop it and do this one here.
            stopHelper()
            return try SensitiveDetector.detect(in: image)
        }
    }

    private func runningHelper() -> Process? {
        if let process, process.isRunning { return process }
        stopHelper()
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

/// The pipe format between the app and CatHideOCR.
/// Request: width, height (UInt32 little endian) + RGBA8 pixels.
/// Response: length (UInt32) + JSON array of PrivacySuggestion.
public enum OCRWire {
    public static func request(for image: CGImage) -> Data {
        let w = image.width, h = image.height
        var pixels = Data(count: w * h * 4)
        pixels.withUnsafeMutableBytes { raw in
            if let ctx = CGContext(
                data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) {
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
        }
        var data = Data()
        data.append(uint32(w))
        data.append(uint32(h))
        data.append(pixels)
        return data
    }

    /// nil when the app has gone away (end of input).
    public static func readRequest(from handle: FileHandle) -> CGImage? {
        guard let header = readExactly(8, from: handle) else { return nil }
        let w = Int(value(header, 0)), h = Int(value(header, 4))
        guard w > 0, h > 0, w * h <= 400_000_000 / 4,
              let pixels = readExactly(w * h * 4, from: handle),
              let provider = CGDataProvider(data: pixels as CFData) else { return nil }
        return CGImage(
            width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )
    }

    public static func response(_ found: [PrivacySuggestion]) throws -> Data {
        let json = try JSONEncoder().encode(found)
        var data = uint32(json.count)
        data.append(json)
        return data
    }

    public static func readResponse(from handle: FileHandle) -> [PrivacySuggestion]? {
        guard let header = readExactly(4, from: handle),
              let json = readExactly(Int(value(header, 0)), from: handle) else { return nil }
        return try? JSONDecoder().decode([PrivacySuggestion].self, from: json)
    }

    private static func uint32(_ n: Int) -> Data {
        withUnsafeBytes(of: UInt32(n).littleEndian) { Data($0) }
    }

    private static func value(_ data: Data, _ offset: Int) -> UInt32 {
        data.subdata(in: offset..<offset + 4).withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
    }

    private static func readExactly(_ count: Int, from handle: FileHandle) -> Data? {
        guard count > 0 else { return Data() }
        var data = Data()
        while data.count < count {
            guard let chunk = try? handle.read(upToCount: count - data.count), !chunk.isEmpty else { return nil }
            data.append(chunk)
        }
        return data
    }
}
