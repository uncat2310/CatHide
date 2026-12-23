import Foundation

extension ReleaseInfo.Package {
    /// Persist partial progress in a digest-specific file; a new release
    /// cannot append to the previous one. A server ignoring Range restarts it.
    static func startOffset(status: Int, range: String?, requested: Int, total: Int) throws -> Int {
        if status == 200 { return 0 }
        guard status == 206, range == "bytes \(requested)-\(total - 1)/\(total)" else {
            throw URLError(.badServerResponse)
        }
        return requested
    }

    public func download(in directory: URL) async throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent(digest + ".partial")
        if !fm.fileExists(atPath: file.path) {
            try Data().write(to: file, options: .withoutOverwriting)
        }
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .linkCountKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, values.linkCount == 1,
              let have = values.fileSize else { throw UpdateError.invalidData }
        if have >= bytes {
            if (try? UpdateArchive.verify(file, package: self)) != nil { return file }
            try FileHandle.truncate(file)
        }
        let offset = have < bytes ? have : 0
        var request = URLRequest(url: url, timeoutInterval: 45)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
        let session = ReleaseSession.make()
        defer { session.invalidateAndCancel() }
        let (stream, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, ReleaseSession.allows(http.url) else { throw UpdateError.untrustedSource }
        var position = try Self.startOffset(status: http.statusCode, range: http.value(forHTTPHeaderField: "Content-Range"),
                                            requested: offset, total: bytes)
        guard http.expectedContentLength <= 0 || http.expectedContentLength == bytes - position else {
            throw URLError(.badServerResponse)
        }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(position))
        try handle.seek(toOffset: UInt64(position))
        var chunk = Data()
        chunk.reserveCapacity(128 << 10)
        for try await byte in stream {
            guard position < bytes else { throw UpdateError.invalidData }
            position += 1
            chunk.append(byte)
            if chunk.count == 128 << 10 {
                try Task.checkCancellation()
                try handle.write(contentsOf: chunk)
                chunk.removeAll(keepingCapacity: true)
            }
        }
        if !chunk.isEmpty { try handle.write(contentsOf: chunk) }
        guard position == bytes else { throw URLError(.networkConnectionLost) }
        return file
    }
}

private extension FileHandle {
    static func truncate(_ url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 0)
    }
}
