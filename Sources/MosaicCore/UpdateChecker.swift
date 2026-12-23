import Foundation

public struct SemanticVersion: Comparable, Equatable, Sendable {
    public let major: Int
    public let minor: Int
    public let patch: Int
    private let preview: Bool

    public init?(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let version = trimmed.dropFirst(trimmed.first == "v" || trimmed.first == "V" ? 1 : 0)
        let fields = version.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard let core = fields.first, fields.last?.isEmpty == false else { return nil }
        let parts = core.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count), parts.allSatisfy({ part in
            !part.isEmpty && part.utf8.allSatisfy { (48...57).contains($0) }
        }) else { return nil }
        let values = parts.compactMap { Int($0) }
        guard values.count == parts.count else { return nil }
        major = values[0]
        minor = values.count > 1 ? values[1] : 0
        patch = values.count > 2 ? values[2] : 0
        preview = fields.count > 1
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.major, lhs.minor, lhs.patch, lhs.preview ? 0 : 1) <
            (rhs.major, rhs.minor, rhs.patch, rhs.preview ? 0 : 1)
    }
}

public enum UpdateCheckResult: Equatable, Sendable {
    case notConfigured(currentVersion: String)
    case upToDate(currentVersion: String)
    case updateAvailable(currentVersion: String, latestVersion: String, releaseURL: URL, releaseNotes: String)
    case failed(String)
}

public struct UpdateSchedule: Sendable {
    public var last: Date?
    public var step: Int?

    public init(last: Date?, step: Int?) {
        self.last = last
        self.step = step
    }

    public func remaining(at now: Date, background: Bool) -> TimeInterval {
        guard let last, now >= last else { return 0 }
        let intervals = [75.0, 180, 900]
        let delay = background ? (step.flatMap { intervals.indices.contains($0) ? intervals[$0] : nil } ?? 14400) : 86400
        return max(0, delay - now.timeIntervalSince(last))
    }

    public mutating func success(at now: Date, followUp: Bool) {
        let elapsed = last.map { now.timeIntervalSince($0) } ?? -1
        if followUp {
            let old = max(-1, min(3, step ?? -1))
            step = elapsed < 0 || elapsed >= 86400 ? 0 : min(3, old + 1)
        } else { step = nil }
        last = now
    }

    public static func retry(_ index: Int) -> TimeInterval {
        [5.0, 15, 30, 60, 120, 300][min(5, max(0, index))]
    }
}

public struct ReleaseInfo: Sendable {
    public let version: String
    public let url: URL
    public let notes: String
    public let package: Package?

    public struct Package: Sendable {
        public let url: URL
        public let bytes: Int
        public let digest: String
    }
}

public enum UpdateError: LocalizedError {
    case invalidRelease, invalidData, signature, unavailable, untrustedSource
    public var errorDescription: String? {
        switch self {
        case .invalidRelease: "发布信息不完整"
        case .invalidData: "更新包校验失败"
        case .signature: "更新签名与当前应用不符"
        case .unavailable: "请从发布页手动更新"
        case .untrustedSource: "更新来源不受信任"
        }
    }
}

private struct Feed: Decodable {
    let tag_name: String
    let html_url: String
    let body: String?
    let draft: Bool?
    let prerelease: Bool?
    let assets: [Asset]?

    struct Asset: Decodable {
        let name: String
        let browser_download_url: String
        let size: Int
        let digest: String?
    }
}

/// Only allow GitHub's API and release download hosts. Sessions have no disk
/// cache, cookies or credentials, including across the signed asset redirect.
final class ReleaseSession: NSObject, URLSessionTaskDelegate {
    static func allows(_ url: URL?) -> Bool {
        guard let url, url.scheme == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, let host = url.host else { return false }
        return ["api.github.com", "github.com", "objects.githubusercontent.com",
                "release-assets.githubusercontent.com", "github-releases.githubusercontent.com"].contains(host)
    }

    static func make() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        return URLSession(configuration: config, delegate: ReleaseSession(), delegateQueue: nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(Self.allows(request.url) ? request : nil)
    }
}

public enum UpdateChecker {
    public static var currentAppVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
    }

    public static var configuredGitHubRepo: String {
        (Bundle.main.infoDictionary?["CatHideGitHubRepo"] as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func parse(_ data: Data, current: String, repo: String) throws -> ReleaseInfo? {
        let release = try JSONDecoder().decode(Feed.self, from: data)
        let tag = release.tag_name
        guard !tag.contains("-"), !tag.contains("/"), release.draft != true, release.prerelease != true,
              let installed = SemanticVersion(current), let version = SemanticVersion(tag),
              release.html_url == "https://github.com/\(repo)/releases/tag/\(tag)",
              let page = URL(string: release.html_url) else { throw UpdateError.invalidRelease }
        guard version > installed else { return nil }
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        let names = [architecture, "universal"].map { "CatHide-\(tag)-macOS-\($0).zip" }
        let package = names.lazy.compactMap { name -> ReleaseInfo.Package? in
            guard let asset = release.assets?.first(where: { $0.name == name }),
                  (1...134_217_728).contains(asset.size),
                  asset.browser_download_url == "https://github.com/\(repo)/releases/download/\(tag)/\(name)",
                  let url = URL(string: asset.browser_download_url),
                  let hash = asset.digest?.lowercased(), hash.hasPrefix("sha256:"), hash.utf8.count == 71,
                  hash.dropFirst(7).allSatisfy({ $0.isHexDigit }) else { return nil }
            return ReleaseInfo.Package(url: url, bytes: asset.size, digest: String(hash.dropFirst(7)))
        }.first
        return ReleaseInfo(version: tag, url: page, notes: String((release.body ?? "").prefix(600)), package: package)
    }

    public static func latest(current: String = currentAppVersion, repo: String = configuredGitHubRepo) async throws -> ReleaseInfo? {
        guard repo.split(separator: "/", omittingEmptySubsequences: false).count == 2,
              repo.split(separator: "/").count == 2, !repo.contains(".."),
              repo.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_./".contains($0)) }),
              let url = URL(string: "https://api.github.com/repos/\(repo)/releases/latest") else {
            throw UpdateError.invalidRelease
        }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("CatHide/\(current)", forHTTPHeaderField: "User-Agent")
        let session = ReleaseSession.make()
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, ReleaseSession.allows(http.url) else { throw UpdateError.untrustedSource }
        if http.statusCode == 404 { return nil }
        guard http.statusCode == 200, data.count <= 2 << 20 else { throw URLError(.badServerResponse) }
        return try parse(data, current: current, repo: repo)
    }

    public static func checkForUpdates(currentVersion: String = currentAppVersion,
                                       githubRepo: String = configuredGitHubRepo) async -> UpdateCheckResult {
        guard !githubRepo.isEmpty else { return .notConfigured(currentVersion: currentVersion) }
        do {
            if let info = try await latest(current: currentVersion, repo: githubRepo) {
                return .updateAvailable(currentVersion: currentVersion, latestVersion: info.version,
                                        releaseURL: info.url, releaseNotes: info.notes)
            }
            return .upToDate(currentVersion: currentVersion)
        } catch { return .failed(error.localizedDescription) }
    }
}
