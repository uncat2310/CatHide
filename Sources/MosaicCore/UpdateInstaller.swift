import Darwin
import Foundation
import Security

public enum UpdateInstaller {
    /// The installer never elevates permissions or changes the signing identity.
    private static func code(_ url: URL, require: SecRequirement? = nil) throws -> SecStaticCode {
        let none = SecCSFlags()
        var ref: SecStaticCode?
        var info: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        guard SecStaticCodeCreateWithPath(url as CFURL, none, &ref) == errSecSuccess, let ref,
              SecStaticCodeCheckValidity(ref, flags, require) == errSecSuccess,
              SecCodeCopySigningInformation(ref, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let details = info as? [String: Any],
              details[kSecCodeInfoIdentifier as String] as? String == "com.local.cathide",
              let certs = details[kSecCodeInfoCertificates as String] as? [SecCertificate], !certs.isEmpty
        else { throw UpdateError.signature }
        return ref
    }

    public static func version(_ app: URL) throws -> SemanticVersion {
        let info = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        guard let plist = try PropertyListSerialization.propertyList(from: info, format: nil) as? [String: Any],
              plist["CFBundleIdentifier"] as? String == "com.local.cathide",
              plist["CFBundleExecutable"] as? String == "CatHide",
              let name = plist["CFBundleShortVersionString"] as? String, let version = SemanticVersion(name)
        else { throw UpdateError.invalidData }
        if let minimum = plist["LSMinimumSystemVersion"] as? String, let os = SemanticVersion(minimum),
           !ProcessInfo.processInfo.isOperatingSystemAtLeast(.init(majorVersion: os.major, minorVersion: os.minor, patchVersion: os.patch)) {
            throw UpdateError.unavailable
        }
        return version
    }

    public static func validate(_ candidate: URL, current: URL, tag: String) throws {
        let installed = try code(current)
        var requirement: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(installed, SecCSFlags(), &requirement) == errSecSuccess,
              let requirement else { throw UpdateError.signature }
        _ = try code(candidate, require: requirement)
        let next = try version(candidate)
        guard next == SemanticVersion(tag), next > (try version(current)) else { throw UpdateError.invalidRelease }
    }

    /// Build a private sibling on the same filesystem. A complete, validated
    /// app is the only object that can be passed to the swap helper.
    public static func stage(_ release: ReleaseInfo, archive: URL, current: URL) throws -> URL {
        guard let package = release.package else { throw UpdateError.unavailable }
        let data = try UpdateArchive.verify(archive, package: package)
        let dir = current.deletingLastPathComponent().appendingPathComponent(".CatHide-update-" + UUID().uuidString)
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            try UpdateArchive.extract(data, into: dir)
            let candidate = dir.appendingPathComponent("CatHide.app")
            try validate(candidate, current: current, tag: release.version)
            try Task.checkCancellation()
            return candidate
        } catch {
            try? fm.removeItem(at: dir)
            throw error
        }
    }

    /// The old version stays in place until staging has finished and the
    /// parent has quit. Keep it intact if a rollback itself cannot complete.
    @MainActor public static func install(
        candidate: URL, current: URL, tag: String, launch: (URL) async throws -> Void
    ) async throws {
        try validate(candidate, current: current, tag: tag)
        try swap(current, with: candidate)
        do {
            try await launch(current)
        } catch {
            try swap(current, with: candidate)
            throw error
        }
    }

    private static func swap(_ app: URL, with other: URL) throws {
        guard renamex_np(app.path, other.path, UInt32(RENAME_SWAP)) == 0 else { throw UpdateError.unavailable }
    }
}
