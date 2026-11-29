import AppKit
import MosaicCore
import SwiftUI

extension Notification.Name {
    static let catHideOpenImage = Notification.Name("CatHide.openImage")
    static let catHideExportImage = Notification.Name("CatHide.exportImage")
    static let catHideBatchExport = Notification.Name("CatHide.batchExport")
    static let catHideRequestCloseToHome = Notification.Name("CatHide.requestCloseToHome")
    static let catHideZoomIn = Notification.Name("CatHide.zoomIn")
    static let catHideZoomOut = Notification.Name("CatHide.zoomOut")
    static let catHideShowGuide = Notification.Name("CatHide.showGuide")
    static let catHideCheckUpdates = Notification.Name("CatHide.checkUpdates")
    static let catHideSmartCompress = Notification.Name("CatHide.smartCompress")
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static weak var documentState: MosaicDocumentState?
    static var pendingURLs: [URL] = []
    /// Screenshots sent to the editor before its window existed.
    static var pendingCaptures: [(CGImage, String, [MosaicStroke])] = []
    /// Set by the main window's view; reopens the window after it was closed.
    static var openMainWindowAction: (() -> Void)?

    private var windowCloseObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let launchedAtLogin = Self.wasLaunchedAsLoginItem()
        NSApp.setActivationPolicy(launchedAtLogin ? .accessory : .regular)
        applyStoredAppearance()
        ScreenshotController.shared.installShortcut()
        ScreenCapture.warmUp()
        windowCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: nil, queue: .main
        ) { note in
            let window = note.object as? NSWindow
            MainActor.assumeIsolated {
                guard let window else { return }
                Self.windowWillClose(window)
            }
        }
        if launchedAtLogin {
            // Start quietly in the menu bar.
            DispatchQueue.main.async {
                for window in NSApp.windows where Self.isMainWindow(window) {
                    window.close()
                }
            }
        } else {
            NSApp.activate(ignoringOtherApps: true)
            // SwiftUI may restore the window as closed; a normal launch should always show it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                if !Self.isMainWindowVisible {
                    Self.showMainWindow()
                }
            }
        }
    }

    func applyStoredAppearance() {
        let raw = UserDefaults.standard.string(forKey: "catHide.appearance") ?? AppAppearance.system.rawValue
        let mode = AppAppearance(rawValue: raw) ?? .system
        CatHideApp.applyAppearance(mode)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard !urls.isEmpty else { return }
        Self.showMainWindow()
        if let state = Self.documentState {
            if state.hasImage {
                state.appendImages(from: urls)
            } else {
                state.loadImages(from: urls)
            }
        } else {
            Self.pendingURLs.append(contentsOf: urls)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !ResidentMode.isEnabled
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            Self.showMainWindow()
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        ScreenshotOutput.removeTemporaryFiles()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let state = Self.documentState, state.hasUnsavedChanges else {
            return .terminateNow
        }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "还有 \(state.unsavedCount) 张已编辑图片尚未导出"
        alert.informativeText = "退出后未导出的打码或裁剪修改将会丢失。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "仍然退出")
        alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    // MARK: - Window and background mode

    static func isMainWindow(_ window: NSWindow) -> Bool {
        window.identifier?.rawValue.hasPrefix("main") == true
    }

    static var isMainWindowVisible: Bool {
        NSApp.windows.contains { isMainWindow($0) && $0.isVisible }
    }

    static func showMainWindow() {
        if documentState?.hasImage == true {
            DetectionService.shared.warmUp()
        }
        NSApp.setActivationPolicy(.regular)
        if let window = NSApp.windows.first(where: { isMainWindow($0) }), window.isVisible || window.isMiniaturized {
            window.deminiaturize(nil)
            window.makeKeyAndOrderFront(nil)
        } else {
            openMainWindowAction?()
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Set by the main window's view (SwiftUI's openSettings); a fallback for the menu item.
    static var openSettingsAction: (() -> Void)?
    static var openWelcomeAction: (() -> Void)?

    /// 欢迎与权限设置 window.
    static func showWelcome() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        openWelcomeAction?()
    }

    /// Opens 设置… the same way the app menu's ⌘, item does. The old
    /// `showSettingsWindow:` action is ignored by current macOS.
    static func showSettings() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async {
            if let openSettingsAction {
                openSettingsAction()
            } else if let appMenu = NSApp.mainMenu?.items.first?.submenu,
                      let index = appMenu.items.firstIndex(where: { $0.keyEquivalent == "," && $0.keyEquivalentModifierMask == .command }) {
                appMenu.performActionForItem(at: index)
            } else {
                NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
            }
            // The window can open behind other apps while the app was in the background.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                NSApp.activate(ignoringOtherApps: true)
                NSApp.windows.first { isSettingsWindow($0) && $0.isVisible }?.makeKeyAndOrderFront(nil)
            }
        }
    }

    static func isSettingsWindow(_ window: NSWindow) -> Bool {
        window.identifier?.rawValue.localizedCaseInsensitiveContains("settings") == true
    }

    static func openInEditor(_ image: CGImage, fileName: String, strokes: [MosaicStroke] = []) {
        showMainWindow()
        if let state = documentState {
            state.openCapturedImage(image, fileName: fileName, strokes: strokes)
        } else {
            pendingCaptures.append((image, fileName, strokes))
        }
    }

    /// Closing the window is a pause, not an end: the open images and their edits stay as they
    /// are for when the window comes back (only ⌘Q asks about unexported edits). With the last
    /// window gone the app leaves the Dock and waits in the menu bar.
    private static func windowWillClose(_ closing: NSWindow) {
        if isMainWindow(closing) {
            // The 自动识别 helper holds ~80 MB of Vision model; give it back if the window
            // stays closed for a while. Reopening with pictures warms it up again.
            DetectionService.shared.releaseLater(after: 180)
        }
        guard ResidentMode.isEnabled, closing.styleMask.contains(.titled) else { return }
        DispatchQueue.main.async {
            let others = NSApp.windows.contains {
                $0 !== closing && $0.isVisible && $0.level == .normal && $0.styleMask.contains(.titled)
            }
            if !others {
                NSApp.setActivationPolicy(.accessory)
            }
        }
    }

    private static func wasLaunchedAsLoginItem() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent else { return false }
        return event.eventID == kAEOpenApplication
            && event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }
}

@main
struct CatHideApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @AppStorage("catHide.appearance") private var appearanceRawValue = AppAppearance.system.rawValue
    @State private var state = MosaicDocumentState()
    @State private var shortcutStore = ShortcutStore()
    @AppStorage(ResidentMode.key) private var residentInMenuBar = true

    private func isActionDisabled(_ action: AppShortcutAction, baseDisabled: Bool = false) -> Bool {
        if baseDisabled { return true }
        return shortcutStore.combo(for: action).isSingleKeyWithoutModifier && state.isEditingTextInput
    }

    static func applyAppearance(_ mode: AppAppearance) {
        switch mode {
        case .system:
            NSApp.appearance = nil
        case .light:
            NSApp.appearance = NSAppearance(named: .aqua)
        case .dark:
            NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }

    var body: some Scene {
        Window("猫猫藏藏", id: "main") {
            ContentView(state: state, shortcutStore: shortcutStore)
                .frame(minWidth: 740, minHeight: 480)
                .onAppear {
                    Self.applyAppearance(AppAppearance(rawValue: appearanceRawValue) ?? .system)
                    AppDelegate.documentState = state
                    if !AppDelegate.pendingURLs.isEmpty {
                        let urls = AppDelegate.pendingURLs
                        AppDelegate.pendingURLs.removeAll()
                        state.loadImages(from: urls)
                    }
                    for (image, name, strokes) in AppDelegate.pendingCaptures {
                        state.openCapturedImage(image, fileName: name, strokes: strokes)
                    }
                    AppDelegate.pendingCaptures.removeAll()
                }
                .onChange(of: appearanceRawValue) { _, newValue in
                    Self.applyAppearance(AppAppearance(rawValue: newValue) ?? .system)
                }
        }
        .defaultSize(width: 980, height: 680)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(after: .appInfo) {
                Divider()

                Button("使用说明与快捷键…") {
                    NotificationCenter.default.post(name: .catHideShowGuide, object: nil)
                }
                .keyboardShortcut("/", modifiers: .command)

                Button("欢迎与权限设置…") {
                    AppDelegate.showWelcome()
                }

                Button("检查更新…") {
                    NotificationCenter.default.post(name: .catHideCheckUpdates, object: nil)
                }
            }

            CommandGroup(replacing: .help) {
                Button("猫猫藏藏 使用说明与快捷键…") {
                    NotificationCenter.default.post(name: .catHideShowGuide, object: nil)
                }
            }

            CommandGroup(replacing: .newItem) {
                Button("截图") {
                    ScreenshotController.shared.start()
                }

                Divider()

                Button("打开文件或文件夹…") {
                    NotificationCenter.default.post(name: .catHideOpenImage, object: nil)
                }
                .applyShortcut(shortcutStore.combo(for: .openImage))
                .disabled(isActionDisabled(.openImage))

                Button("从列表移除当前项") {
                    state.removeItem(at: state.currentIndex)
                }
                .applyShortcut(shortcutStore.combo(for: .removeCurrentImage))
                .disabled(isActionDisabled(.removeCurrentImage, baseDisabled: !state.hasImage || state.isCropping))

                Button("关闭图片并返回主界面") {
                    NotificationCenter.default.post(name: .catHideRequestCloseToHome, object: nil)
                }
                .applyShortcut(shortcutStore.combo(for: .closeToHome))
                .disabled(isActionDisabled(.closeToHome, baseDisabled: !state.hasImage))
            }

            CommandGroup(replacing: .saveItem) {
                Button("导出当前文件…") {
                    NotificationCenter.default.post(name: .catHideExportImage, object: nil)
                }
                .applyShortcut(shortcutStore.combo(for: .exportCurrent))
                .disabled(isActionDisabled(.exportCurrent, baseDisabled: !state.hasImage || state.isCropping))

                Button("智能压缩…") {
                    NotificationCenter.default.post(name: .catHideSmartCompress, object: nil)
                }
                .applyShortcut(shortcutStore.combo(for: .smartCompress))
                .disabled(isActionDisabled(.smartCompress, baseDisabled: !state.hasImage || state.isCropping))

                Button("批量导出已打码文件…") {
                    NotificationCenter.default.post(name: .catHideBatchExport, object: nil)
                }
                .applyShortcut(shortcutStore.combo(for: .batchExport))
                .disabled(isActionDisabled(.batchExport, baseDisabled: !state.isMultiImageMode || state.modifiedCount == 0 || state.isCropping))
            }

            CommandGroup(replacing: .undoRedo) {
                Button("撤销") {
                    state.undo()
                }
                .applyShortcut(shortcutStore.combo(for: .undo))
                .disabled(isActionDisabled(.undo, baseDisabled: !state.canUndo))

                Button("重做") {
                    state.redo()
                }
                .applyShortcut(shortcutStore.combo(for: .redo))
                .disabled(isActionDisabled(.redo, baseDisabled: !state.canRedo))
            }

            CommandGroup(replacing: .pasteboard) {
                Button("复制结果") {
                    state.copyToPasteboard()
                }
                .applyShortcut(shortcutStore.combo(for: .copyResult))
                .disabled(isActionDisabled(.copyResult, baseDisabled: !state.hasImage))

                Button("粘贴图片") {
                    state.pasteFromPasteboard()
                }
                .applyShortcut(shortcutStore.combo(for: .pasteImage))
                .disabled(isActionDisabled(.pasteImage))

                Divider()

                Button("复原到原图") {
                    state.restoreOriginal()
                }
                .applyShortcut(shortcutStore.combo(for: .clearAll))
                .disabled(isActionDisabled(.clearAll, baseDisabled: !state.canRestore))
            }

            CommandMenu("工具") {
                Button("涂抹打码") {
                    state.tool = .mosaic
                }
                .applyShortcut(shortcutStore.combo(for: .toolMosaic))
                .disabled(isActionDisabled(.toolMosaic, baseDisabled: state.isCropping))

                Button("框选打码") {
                    state.tool = .rectangle
                }
                .applyShortcut(shortcutStore.combo(for: .toolRectangle))
                .disabled(isActionDisabled(.toolRectangle, baseDisabled: state.isCropping))

                Button("橡皮擦") {
                    state.tool = .eraser
                }
                .applyShortcut(shortcutStore.combo(for: .toolEraser))
                .disabled(isActionDisabled(.toolEraser, baseDisabled: state.isCropping))

                Button("画笔") {
                    state.tool = .pen
                }
                .applyShortcut(shortcutStore.combo(for: .toolPen))
                .disabled(isActionDisabled(.toolPen, baseDisabled: state.isCropping))

                Button("箭头") {
                    state.tool = .arrow
                }
                .applyShortcut(shortcutStore.combo(for: .toolArrow))
                .disabled(isActionDisabled(.toolArrow, baseDisabled: state.isCropping))

                Divider()

                Button(state.isCropping ? "取消裁剪" : "裁剪图片") {
                    if state.isCropping {
                        state.cancelCrop()
                    } else {
                        state.beginCrop()
                    }
                }
                .applyShortcut(shortcutStore.combo(for: .toggleCrop))
                .disabled(isActionDisabled(.toggleCrop, baseDisabled: !state.canCrop && !state.isCropping))

                Button(state.suggestions == nil ? "自动识别隐私信息" : "取消自动识别") {
                    if state.suggestions != nil {
                        state.cancelSuggestions()
                    } else {
                        Task { await state.startAutoDetect() }
                    }
                }
                .applyShortcut(shortcutStore.combo(for: .autoDetect))
                .disabled(isActionDisabled(.autoDetect, baseDisabled: !state.canAutoDetect))

                Divider()

                Button("增大笔刷") {
                    state.adjustBrushSize(by: 8)
                }
                .applyShortcut(shortcutStore.combo(for: .brushLarger))
                .disabled(isActionDisabled(.brushLarger, baseDisabled: state.isCropping || state.tool == .rectangle || state.tool.isAnnotation))

                Button("减小笔刷") {
                    state.adjustBrushSize(by: -8)
                }
                .applyShortcut(shortcutStore.combo(for: .brushSmaller))
                .disabled(isActionDisabled(.brushSmaller, baseDisabled: state.isCropping || state.tool == .rectangle || state.tool.isAnnotation))
            }

            CommandMenu("视图") {
                Button("上一张图片") {
                    state.selectPrevious()
                }
                .applyShortcut(shortcutStore.combo(for: .previousImage))
                .disabled(isActionDisabled(.previousImage, baseDisabled: !state.canSelectPrevious))

                Button("下一张图片") {
                    state.selectNext()
                }
                .applyShortcut(shortcutStore.combo(for: .nextImage))
                .disabled(isActionDisabled(.nextImage, baseDisabled: !state.canSelectNext))

                Button("上一页") {
                    state.selectPreviousPage()
                }
                .keyboardShortcut(.pageUp, modifiers: [])
                .disabled(state.currentPDFPage == nil ? !state.canSelectPrevious : !state.canSelectPreviousPage)

                Button("下一页") {
                    state.selectNextPage()
                }
                .keyboardShortcut(.pageDown, modifiers: [])
                .disabled(state.currentPDFPage == nil ? !state.canSelectNext : !state.canSelectNextPage)

                Divider()

                Button("放大") {
                    NotificationCenter.default.post(name: .catHideZoomIn, object: nil)
                }
                .applyShortcut(shortcutStore.combo(for: .zoomIn))
                .disabled(isActionDisabled(.zoomIn, baseDisabled: !state.hasImage))

                Button("缩小") {
                    NotificationCenter.default.post(name: .catHideZoomOut, object: nil)
                }
                .applyShortcut(shortcutStore.combo(for: .zoomOut))
                .disabled(isActionDisabled(.zoomOut, baseDisabled: !state.hasImage))

                Divider()

                Button("适应窗口") {
                    state.zoomFit()
                }
                .applyShortcut(shortcutStore.combo(for: .zoomFit))
                .disabled(isActionDisabled(.zoomFit, baseDisabled: !state.hasImage))

                Button("实际大小") {
                    state.zoomActualSize()
                }
                .applyShortcut(shortcutStore.combo(for: .zoomActual))
                .disabled(isActionDisabled(.zoomActual, baseDisabled: !state.hasImage))

                Divider()

                Picker("外观主题", selection: $appearanceRawValue) {
                    ForEach(AppAppearance.allCases) { mode in
                        Text(mode.title).tag(mode.rawValue)
                    }
                }
            }
        }

        Settings {
            ShortcutSettingsView(state: state, store: shortcutStore)
        }

        Window("欢迎使用猫猫藏藏", id: WelcomeView.windowID) {
            WelcomeView()
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        // Read-only on purpose: SwiftUI writes back to this binding while it sets the item up,
        // and writing to the App's own storage re-runs the whole App body in a loop.
        MenuBarExtra(isInserted: Binding(get: { residentInMenuBar }, set: { _ in })) {
            MenuBarMenu()
        } label: {
            MenuBarLabel()
        }
    }
}
