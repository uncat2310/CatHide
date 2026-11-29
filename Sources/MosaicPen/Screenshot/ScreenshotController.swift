import AppKit
import KeyboardShortcuts
import MosaicCore
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

/// Settings for running in the background.
enum ResidentMode {
    static let key = "catHide.residentInMenuBar"

    /// Closing the window keeps the app in the menu bar so the screenshot shortcut still works.
    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? true
    }

    static var launchesAtLogin: Bool {
        SMAppService.mainApp.status == .enabled
    }

    /// Returns an error message, or nil when it worked.
    static func setLaunchesAtLogin(_ on: Bool) -> String? {
        do {
            if on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}

/// Global shortcut → frozen-screen selection → clipboard / file / editor.
@MainActor
final class ScreenshotController {
    static let shared = ScreenshotController()

    private var session: CaptureSession?
    private var isStarting = false
    /// The app that was in front before the capture; it gets focus back so ⌘V works right away.
    private var previousApp: NSRunningApplication?

    func installShortcut() {
        KeyboardShortcuts.onKeyDown(for: .screenshot) { [weak self] in
            self?.start()
        }
    }

    func start() {
        if let session {
            session.cancel()
            return
        }
        guard !isStarting else { return }
        guard ScreenCapture.hasPermission else {
            askForPermission()
            return
        }
        let front = NSWorkspace.shared.frontmostApplication
        previousApp = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front
        isStarting = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isStarting = false }
            do {
                let screens = try await ScreenCapture.freezeAllScreens()
                let session = CaptureSession(screens: screens) { [weak self] image, marks, scale, action in
                    self?.finish(image: image, marks: marks, scale: scale, action: action)
                }
                self.session = session
                session.show()
            } catch ScreenCaptureError.noPermission {
                self.askForPermission()
            } catch {
                self.showAlert(error.localizedDescription, info: "请稍后再试。如果一直失败，可以在系统设置里关掉再重新打开猫猫藏藏的「屏幕录制」权限。")
            }
        }
    }

    private func finish(image: CGImage?, marks: [CapturePixelMark], scale: CGFloat, action: CaptureAction?) {
        session = nil
        defer { Self.returnFreedMemory() }
        guard let image, let action else {
            returnFocus()
            return
        }
        switch action {
        case .copy:
            ScreenshotOutput.copy(image, scale: scale)
            returnFocus()
        case .save:
            save(image, scale: scale)
        case .edit:
            previousApp = nil
            AppDelegate.openInEditor(image, fileName: ScreenshotOutput.defaultFileName(), strokes: marks.map(Self.stroke))
        }
    }

    /// Overlay marks become ordinary editor strokes: undoable one by one, and hidden while
    /// holding 对比原图.
    private static func stroke(_ mark: CapturePixelMark) -> MosaicStroke {
        switch mark.kind {
        case .pen:
            MosaicStroke(tool: .pen, diameter: mark.width, points: mark.points, color: .red)
        case .arrow:
            MosaicStroke(tool: .arrow, diameter: mark.width, points: mark.points, color: .red)
        case .mosaic:
            MosaicStroke(tool: .mosaic, diameter: mark.width, points: mark.points, effectStyle: .mosaic, granularity: .fine)
        }
    }

    /// A capture briefly holds a full-screen image or two; once it is gone, hand the freed
    /// pages back to the system so the idle app stays as small as before.
    static func returnFreedMemory() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            malloc_zone_pressure_relief(nil, 0)
        }
    }

    private func save(_ image: CGImage, scale: CGFloat) {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = ScreenshotOutput.defaultFileName()
        panel.directoryURL = UserDefaults.standard.url(forKey: "catHide.screenshotSaveDir")
            ?? FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
        panel.level = .modalPanel
        if panel.runModal() == .OK, let url = panel.url {
            UserDefaults.standard.set(url.deletingLastPathComponent(), forKey: "catHide.screenshotSaveDir")
            if let data = ScreenshotOutput.pngData(image, scale: scale) {
                do {
                    try data.write(to: url, options: .atomic)
                } catch {
                    showAlert("保存失败", info: error.localizedDescription)
                }
            }
        }
        returnFocus()
    }

    private func returnFocus() {
        defer { previousApp = nil }
        guard let previousApp, !previousApp.isActive else { return }
        previousApp.activate()
    }

    private func askForPermission() {
        // The welcome window has the permission step with live status and a relaunch button.
        if AppDelegate.openWelcomeAction != nil {
            AppDelegate.showWelcome()
            return
        }
        // The first call shows the system prompt; later calls do nothing, so explain it ourselves.
        ScreenCapture.requestPermission()
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "截图需要「屏幕录制」权限"
        alert.informativeText = "请在「系统设置 → 隐私与安全性 → 屏幕与系统录音」里打开「猫猫藏藏」。打开后需要退出并重新打开猫猫藏藏才会生效。\n\n截图只保存在本机剪贴板或你选择的位置，不会上传。"
        alert.addButton(withTitle: "打开系统设置")
        alert.addButton(withTitle: "稍后")
        if alert.runModal() == .alertFirstButtonReturn {
            ScreenCapture.openPermissionSettings()
        }
    }

    private func showAlert(_ title: String, info: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = info
        alert.runModal()
    }
}

/// The menu bar icon's label. It exists from launch on, so it is where the app picks up
/// SwiftUI's openWindow / openSettings, even if the main window has never been shown.
struct MenuBarLabel: View {
    /// Made once: a new image on every update makes the status item redraw itself forever.
    private static let icon = MenuBarIcon.make()

    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Image(nsImage: Self.icon)
            .onAppear(perform: register)
    }

    private func register() {
        let open = openWindow
        let settings = openSettings
        AppDelegate.openMainWindowAction = { open(id: "main") }
        AppDelegate.openSettingsAction = { settings() }
        AppDelegate.openWelcomeAction = { open(id: WelcomeView.windowID) }
    }
}

/// 截图 · 打开猫猫藏藏 · 设置… · 退出
struct MenuBarMenu: View {
    var body: some View {
        Button("截图") {
            // Let the menu close before the screen is frozen.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                ScreenshotController.shared.start()
            }
        }
        .globalKeyboardShortcut(.screenshot)

        Button("打开猫猫藏藏") {
            AppDelegate.showMainWindow()
        }

        Button("设置…") {
            AppDelegate.showSettings()
        }

        Divider()

        Button("退出猫猫藏藏") {
            NSApp.terminate(nil)
        }
    }
}
