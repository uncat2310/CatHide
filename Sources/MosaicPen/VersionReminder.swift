import AppKit
import MosaicCore

@MainActor final class VersionReminder: ObservableObject {
    static let shared = VersionReminder()
    enum Mode { case off, notify, install }

    @Published var mode: Mode {
        didSet {
            guard oldValue != mode else { return }
            prefs.set(mode != .off, forKey: "updates.daily")
            prefs.set(mode == .install, forKey: "updates.background")
            start(immediately: true)
        }
    }
    @Published private(set) var checking = false
    @Published private(set) var status: String?
    @Published private(set) var available: ReleaseInfo?
    private let prefs = UserDefaults.standard
    private var task: Task<Void, Never>?
    private var schedule: UpdateSchedule
    private static let cache = URL.cachesDirectory.appending(path: "com.local.cathide/Updates", directoryHint: .isDirectory)

    private init() {
        let preferences = UserDefaults.standard
        schedule = UpdateSchedule(last: preferences.object(forKey: "updates.last") as? Date,
                                  step: preferences.object(forKey: "updates.step") as? Int)
        let background = preferences.bool(forKey: "updates.background") && ResidentMode.isEnabled
        mode = preferences.bool(forKey: "updates.daily") ? (background ? .install : .notify) : .off
    }

    func checkNow() {
        if let available, checking { show(available); return }
        guard !checking else { return }
        start(immediately: true, manual: true)
    }

    func start(immediately: Bool = false, manual: Bool = false) {
        let old = task
        old?.cancel()
        checking = false
        status = nil
        available = nil
        guard manual || mode != .off else { task = nil; return }
        task = Task {
            // Serialize with any cancelled download before touching its partial file.
            await old?.value
            guard !Task.isCancelled else { return }
            var requested = manual, failures = 0
            let resume = mode == .install && Self.hasPartial
            var delay = immediately || resume ? 0 : schedule.remaining(at: Date(), background: mode == .install)
            repeat {
                do {
                    if delay > 0 { try await Task.sleep(for: .seconds(delay), tolerance: .seconds(min(20, delay / 10))) }
                    try Task.checkCancellation()
                    checking = true
                    status = "正在检查更新…"
                    let release = try await UpdateChecker.latest()
                    try Task.checkCancellation()
                    available = release
                    status = release.map { "发现新版本 " + $0.version } ?? "已是最新版本"
                    if let release {
                        if requested { show(release) }
                        if mode == .install, release.package != nil {
                            try await prepare(release)
                            return
                        }
                    } else if requested { message("已是最新版本 v" + UpdateChecker.currentAppVersion) }
                    failures = 0
                    recordSuccess(followUp: mode == .install && release == nil)
                    delay = schedule.remaining(at: Date(), background: mode == .install)
                } catch {
                    guard !Task.isCancelled else { return }
                    let failure = error.localizedDescription
                    status = failure
                    if requested { message(failure) }
                    // A bad signature / package is not a transient network failure.
                    delay = error is UpdateError ? 14400 : UpdateSchedule.retry(failures)
                    failures += 1
                }
                checking = false
                requested = false
            } while !Task.isCancelled && mode != .off
        }
    }

    private func recordSuccess(followUp: Bool) {
        schedule.success(at: Date(), followUp: followUp)
        prefs.set(schedule.last, forKey: "updates.last")
        prefs.set(schedule.step, forKey: "updates.step")
    }

    private static var hasPartial: Bool {
        let entries = try? FileManager.default.contentsOfDirectory(atPath: cache.path)
        return entries?.contains { $0.hasSuffix(".partial") } == true
    }

    private func prepare(_ release: ReleaseInfo) async throws {
        guard let package = release.package else { throw UpdateError.unavailable }
        status = "正在下载 " + release.version
        let archive = try await package.download(in: Self.cache)
        status = "空闲时安装 " + release.version
        let current = Bundle.main.bundleURL.resolvingSymlinksInPath()
        guard current.lastPathComponent == "CatHide.app" else { throw UpdateError.unavailable }
        try await waitUntilIdle()
        let stage = Task.detached(priority: .utility) {
            try UpdateInstaller.stage(release, archive: archive, current: current)
        }
        let candidate: URL
        do {
            candidate = try await withTaskCancellationHandler { try await stage.value } onCancel: { stage.cancel() }
        } catch {
            if error is UpdateError { try? FileManager.default.removeItem(at: archive) }
            throw error
        }
        let folder = candidate.deletingLastPathComponent()
        var handedOver = false
        defer { if !handedOver { try? FileManager.default.removeItem(at: folder) } }
        try await waitUntilIdle()
        let process = Process()
        process.executableURL = current.appendingPathComponent("Contents/MacOS/CatHideUpdate")
        let id = String(folder.lastPathComponent.dropFirst(".CatHide-update-".count))
        process.arguments = [String(getpid()), id, release.version]
        try process.run()
        handedOver = true
        try? FileManager.default.removeItem(at: archive)
        recordSuccess(followUp: false)
        NSApp.terminate(nil)
    }

    private func waitUntilIdle() async throws {
        while true {
            try Task.checkCancellation()
            guard mode == .install, ResidentMode.isEnabled else { throw UpdateError.unavailable }
            if Self.idle { return }
            try await Task.sleep(for: .seconds(5), tolerance: .seconds(1))
        }
    }

    static var idle: Bool {
        let state = AppDelegate.documentState
        guard !NSApp.isActive, NSApp.modalWindow == nil,
              !Recorder.shared.active, !Recorder.shared.finishing, !ScrollCapture.shared.active,
              !ScreenshotController.shared.isBusy,
              AppDelegate.pendingURLs.isEmpty, AppDelegate.pendingCaptures.isEmpty,
              state?.hasImage != true, state?.queue.isEmpty != false, state?.busyMessage == nil else { return false }
        return !NSApp.windows.contains {
            ($0.isVisible || $0.isMiniaturized) && ($0.isSheet || $0.styleMask.contains(.titled)
                || $0 is ToolWindow || $0 is ResultPanel || AppDelegate.isMainWindow($0))
        }
    }

    func show(_ release: ReleaseInfo) {
        let alert = NSAlert()
        alert.messageText = "发现新版本 " + release.version
        alert.informativeText = release.notes
        alert.addButton(withTitle: "查看发布页")
        alert.addButton(withTitle: "稍后")
        if alert.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(release.url) }
    }

    private func message(_ text: String) {
        let alert = NSAlert()
        alert.messageText = text
        alert.runModal()
    }
}
