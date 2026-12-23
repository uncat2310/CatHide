import AppKit
import MosaicCore

/// Runs only during an explicitly enabled background update. Both paths are
/// derived locally. Command-line arguments never supply an executable path.
@main struct CatHideUpdate {
    @MainActor static func main() async {
        let args = CommandLine.arguments
        guard args.count == 4, let pid = pid_t(args[1]), pid > 1,
              let token = UUID(uuidString: args[2]), let version = SemanticVersion(args[3]) else { return }
        let binary = URL(fileURLWithPath: args[0]).resolvingSymlinksInPath()
        let app = binary.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard app.lastPathComponent == "CatHide.app",
              binary.path == app.appendingPathComponent("Contents/MacOS/CatHideUpdate").path else { return }
        let staging = app.deletingLastPathComponent().appendingPathComponent(".CatHide-update-" + token.uuidString)
        let candidate = staging.appendingPathComponent("CatHide.app")
        guard candidate.resolvingSymlinksInPath().path == candidate.path else { return }
        for _ in 0..<150 where kill(pid, 0) == 0 {
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard kill(pid, 0) != 0, errno == ESRCH,
              !NSRunningApplication.runningApplications(withBundleIdentifier: "com.local.cathide")
                .contains(where: { !$0.isTerminated && $0.bundleURL?.resolvingSymlinksInPath().path == app.path })
        else { return }
        do {
            try await UpdateInstaller.install(candidate: candidate, current: app, tag: args[3], launch: launch)
        } catch {
            // If the exchange could not be reversed, leave the original in
            // staging for recovery. Never start an unvalidated replacement.
            guard let previous = try? UpdateInstaller.version(app), previous < version else { return }
            try? await launch(app)
            return
        }
        try? FileManager.default.removeItem(at: candidate)
        rmdir(staging.path)
    }

    @MainActor private static func launch(_ app: URL) async throws {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        // Another volume may contain a running copy with the same identifier.
        config.createsNewApplicationInstance = true
        config.arguments = ["--after-update"]
        let running = try await NSWorkspace.shared.openApplication(at: app, configuration: config)
        try await Task.sleep(for: .seconds(2))
        guard running.bundleURL?.resolvingSymlinksInPath().path == app.path,
              running.processIdentifier > 1, !running.isTerminated, kill(running.processIdentifier, 0) == 0
        else { throw UpdateError.unavailable }
    }
}
