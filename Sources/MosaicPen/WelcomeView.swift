import AppKit
import KeyboardShortcuts
import SwiftUI

/// Optional, both on first launch and from the app menu.
struct WelcomeView: View {
    static let windowID = "welcome"
    static let doneKey = "catHide.welcomeDone"

    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openSettings) private var openSettings
    @AppStorage("translate.provider") private var provider = TranslationService.Provider.index.rawValue
    @AppStorage(WelcomeView.doneKey) private var welcomeDone = false
    @State private var canTry = false
    @AppStorage("capture.key.e") private var edit = Feature.edit.rawValue
    @AppStorage("capture.key.a") private var redact = Feature.redact.rawValue
    @AppStorage("capture.key.o") private var ocr = Feature.ocr.rawValue
    @AppStorage("capture.key.t") private var translate = Feature.translate.rawValue

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable().interpolation(.high)
                    .frame(width: 62, height: 62).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 8) {
                    Text("欢迎使用猫猫藏藏").font(.title.bold()).accessibilityAddTraits(.isHeader)
                    HStack(spacing: 10) {
                        Text("框选后").foregroundStyle(.secondary)
                        tip(Feature.redact.title, redact)
                        tip(Feature.ocr.title, ocr)
                        tip("翻译", translate)
                        tip("精修", edit)
                    }
                    .font(.body)
                }
            }

            GroupBox {
                VStack(spacing: 9) {
                    LabeledContent("截图快捷键") {
                        GlobalShortcutField(name: .screenshot)
                            .accessibilityLabel("截图与录屏快捷键")
                    }
                    Divider()
                    ScreenPermissionRow { canTry = $0 }
                    Divider()
                    LabeledContent("翻译") {
                        Button {
                            UserDefaults.standard.set(3, forKey: "settings.pane")
                            openSettings()
                        } label: {
                            HStack(spacing: 5) {
                                Text(provider == TranslationService.Provider.index.rawValue ? "哔哩哔哩 · 仅发送待译文字" : provider)
                                Image(systemName: "chevron.right").imageScale(.small)
                            }
                        }
                        .buttonStyle(.link)
                        .help("翻译设置")
                    }
                    Divider()
                    StartupToggles()
                }
                .padding(8)
            }
            .labeledContentStyle(WelcomeRowStyle())
            .toggleStyle(.switch)

            HStack(spacing: 10) {
                Button("使用指南") {
                    finish()
                    AppDelegate.showGuide()
                }
                Spacer()
                if !welcomeDone && canTry {
                    Button("试试截图") {
                        finish()
                        DispatchQueue.main.async {
                            guard !ScreenshotController.shared.isBusy else { return }
                            ScreenshotController.shared.start()
                        }
                    }
                    .help("拖选区域，回车复制，Esc 取消")
                }
                if canTry {
                    Button(welcomeDone ? "完成" : "开始使用", action: finish)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("稍后设置", action: finish)
                }
            }
            .controlSize(.large)
        }
        .padding(.horizontal, 26)
        .padding(.top, 16)
        .padding(.bottom, 22)
        .frame(width: 468)
        .onExitCommand(perform: finish)
        .onDisappear { if !welcomeDone { welcomeDone = true } }
    }

    private func tip(_ title: String, _ key: String) -> some View {
        HStack(spacing: 5) {
            if !key.isEmpty {
                Text(key.uppercased()).font(.body.monospaced().weight(.semibold))
                    .frame(width: 20, height: 20)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
            }
            Text(title)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(key.isEmpty ? title : "按 \(key.uppercased()) \(title)")
    }

    private func finish() {
        welcomeDone = true
        dismissWindow(id: Self.windowID)
    }
}

private struct WelcomeRowStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack {
            configuration.label
            Spacer(minLength: 14)
            configuration.content
        }
    }
}

/// Shared with Settings. Recheck on return from System Settings, never on a timer.
struct ScreenPermissionRow: View {
    var onPermissionChange: (Bool) -> Void = { _ in }
    @State private var allowed = ScreenCapture.hasPermission
    @State private var requested = false
    @State private var message: String?

    var body: some View {
        LabeledContent {
            if allowed {
                GrantedButton(title: "屏幕录制权限", open: openSettings)
            } else {
                Button("前往设置…") {
                    let first = !requested
                    requested = true
                    if first { allowed = ScreenCapture.requestPermission() }
                    if !allowed { openSettings() }
                }
                .buttonStyle(.borderedProminent)
            }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text("屏幕录制权限")
                if !allowed && !requested {
                    Text("允许后即可截图和录屏。")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .onChange(of: allowed, initial: true) { _, value in onPermissionChange(value) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            allowed = ScreenCapture.hasPermission
            if allowed { requested = false; message = nil }
        }
        if requested && !allowed {
            VStack(alignment: .leading, spacing: 8) {
                Label("打开「\(ScreenCapture.permissionAppName)」旁的开关", systemImage: "1.circle")
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Label("按提示重新打开应用", systemImage: "2.circle")
                    Spacer()
                    Button("重新打开", action: relaunch)
                }
            }
            .labelStyle(.titleAndIcon)
        }
        if let message { Text(message).foregroundStyle(.secondary) }
    }

    private func openSettings() {
        message = ScreenCapture.openPermissionSettings() ? nil : "请在系统设置中搜索「屏幕录制」"
    }

    private func relaunch() {
        guard !Recorder.shared.active, !ScrollCapture.shared.active, !ScreenshotController.shared.isBusy else {
            message = "请先结束截图或录屏。"
            return
        }
        // Only relaunch after the user has confirmed any unsaved changes.
        AppDelegate.reopenAfterQuit = true
        NSApp.terminate(nil)
        AppDelegate.reopenAfterQuit = false
    }
}

private struct GrantedButton: View {
    let title: String
    let open: () -> Void
    var body: some View {
        Button(action: open) {
            Label("已允许", systemImage: "checkmark.circle.fill").foregroundStyle(.secondary, .green)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title)已允许，在系统设置中查看")
        .help("在系统设置中查看\(title)")
    }
}

/// Optional. Keep the screen recording walkthrough focused on the first screenshot.
struct AccessibilityPermissionRow: View {
    @State private var allowed = AXIsProcessTrusted()
    var body: some View {
        LabeledContent {
            if allowed {
                GrantedButton(title: ScreenCapture.accessibilityPane, open: ScreenCapture.openAccessibilitySettings)
            } else {
                Button("前往设置…", action: ScreenCapture.openAccessibilitySettings)
            }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(ScreenCapture.accessibilityPane)
                if !allowed { Text("仅自动滚动和划词翻译需要").foregroundStyle(.secondary) }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            allowed = AXIsProcessTrusted()
        }
    }
}

struct StartupToggles: View {
    @AppStorage(ResidentMode.key) private var resident = true
    @State private var launchAtLogin = ResidentMode.launchesAtLogin
    @State private var loginError: String?

    private func option(_ title: String, isOn: Binding<Bool>) -> some View {
        LabeledContent(title) { Toggle(title, isOn: isOn).labelsHidden() }
    }

    var body: some View {
        option("常驻菜单栏", isOn: $resident)
        option("登录时启动", isOn: Binding(
            get: { launchAtLogin },
            set: { on in
                loginError = ResidentMode.setLaunchesAtLogin(on)
                launchAtLogin = ResidentMode.launchesAtLogin
            }))
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            launchAtLogin = ResidentMode.launchesAtLogin
        }
        if let loginError { Text(loginError).foregroundStyle(.red).font(.callout) }
    }
}
