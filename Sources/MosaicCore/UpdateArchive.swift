import Compression
import CryptoKit
import Foundation

/// CatHide releases contain one app, regular files and directories. Refuse
/// links and extra roots. Never pass an untrusted archive path to a shell.
enum UpdateArchive {
    static func verify(_ url: URL, package: ReleaseInfo.Package) throws -> Data {
        // A resumed download may still carry the old file size in NSURL's metadata cache.
        var source = url
        source.removeAllCachedResourceValues()
        let values = try source.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, values.fileSize == package.bytes,
              (1...134_217_728).contains(package.bytes) else { throw UpdateError.invalidData }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard data.count == package.bytes, hash == package.digest else { throw UpdateError.invalidData }
        return data
    }

    static func extract(_ data: Data, into folder: URL) throws {
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            func u16(_ pos: Int) -> Int { Int(UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: pos, as: UInt16.self))) }
            func u32(_ pos: Int) -> Int { Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: pos, as: UInt32.self))) }
            let trailer = data.count - 22
            guard trailer >= 0, u32(trailer) == 0x06054b50, u16(trailer + 20) == 0,
                  u32(trailer + 4) == 0, u16(trailer + 8) == u16(trailer + 10),
                  (1...4096).contains(u16(trailer + 10)) else { throw UpdateError.invalidData }
            let directory = u32(trailer + 16)
            guard directory + u32(trailer + 12) == trailer else { throw UpdateError.invalidData }
            var pos = directory, budget = 384 << 20
            let fm = FileManager.default
            for _ in 0..<u16(trailer + 10) {
                try Task.checkCancellation()
                guard pos + 46 <= trailer, u32(pos) == 0x02014b50 else { throw UpdateError.invalidData }
                let method = u16(pos + 10), stored = u32(pos + 20), size = u32(pos + 24)
                let length = u16(pos + 28), nameStart = pos + 46, local = u32(pos + 42)
                let next = nameStart + length + u16(pos + 30) + u16(pos + 32)
                let mode = u16(pos + 40)
                guard next <= trailer, (1...1024).contains(length), local + 30 <= directory,
                      u32(local) == 0x04034b50, u16(local + 8) == method, u16(local + 6) & 1 == 0,
                      u16(local + 26) == length, [0, 8].contains(method), [0, 0x4000, 0x8000].contains(mode & 0xf000),
                      size <= min(budget, 96 << 20) else { throw UpdateError.invalidData }
                let start = local + 30 + length + u16(local + 28)
                let names = bytes[nameStart..<(nameStart + length)]
                guard start + stored <= directory, names.elementsEqual(bytes[(local + 30)..<(local + 30 + length)]),
                      let path = String(bytes: names, encoding: .utf8),
                      !path.hasPrefix("/"), !path.contains("\\"), !path.contains("\0"), !path.contains(":")
                else { throw UpdateError.invalidData }
                let parts = path.split(separator: "/")
                guard !parts.isEmpty, !parts.contains(".."), !parts.contains(".") else { throw UpdateError.invalidData }
                pos = next
                if parts.first == "__MACOSX" || parts.last?.hasPrefix("._") == true { continue }
                guard parts.first == "CatHide.app" else { throw UpdateError.invalidData }
                if path.hasSuffix("/") { continue }
                guard parts.count >= 3, parts[1] == "Contents" else { throw UpdateError.invalidData }
                let destination = folder.appendingPathComponent(path)
                let dir = destination.deletingLastPathComponent()
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                budget -= size
                let contents: Data
                if method == 0 {
                    guard stored == size else { throw UpdateError.invalidData }
                    contents = data.subdata(in: start..<(start + size))
                } else {
                    var inflated = Data(count: size + 1)
                    let decoded = inflated.withUnsafeMutableBytes { output in
                        compression_decode_buffer(output.baseAddress!.assumingMemoryBound(to: UInt8.self), size + 1, bytes.baseAddress!.assumingMemoryBound(to: UInt8.self) + start,
                                                  stored, nil, COMPRESSION_ZLIB)
                    }
                    guard decoded == size else { throw UpdateError.invalidData }
                    inflated.removeLast()
                    contents = inflated
                }
                try contents.write(to: destination, options: .withoutOverwriting)
                if mode & 0o111 != 0 {
                    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destination.path)
                }
            }
            guard pos == trailer else { throw UpdateError.invalidData }
        }
    }
}
