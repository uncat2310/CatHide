import AppKit
import KeyboardShortcuts
import MosaicCore
import SwiftUI

extension ShortcutCombo {
    var keyEquivalent: KeyEquivalent {
        switch key {
        case "leftArrow": .leftArrow
        case "rightArrow": .rightArrow
        case "upArrow": .upArrow
        case "downArrow": .downArrow
        case "return": .return
        case "space": .space
        case "delete": .delete
        default:
            if let first = key.first {
                KeyEquivalent(first)
            } else {
                KeyEquivalent(" ")
            }
        }
    }

    var eventModifiers: EventModifiers {
        var result: EventModifiers = []
        if modifiers.contains(.command) { result.insert(.command) }
        if modifiers.contains(.shift) { result.insert(.shift) }
        if modifiers.contains(.option) { result.insert(.option) }
        if modifiers.contains(.control) { result.insert(.control) }
        return result
    }

}

extension View {
    func applyShortcut(_ combo: ShortcutCombo) -> some View {
        keyboardShortcut(combo.keyEquivalent, modifiers: combo.eventModifiers)
    }
}

struct ShortcutSettingsView: View {
    @Bindable var state: MosaicDocumentState
    var store: ShortcutStore

    @AppStorage("settings.pane") private var page = 0
    @AppStorage("catHide.lastExportFormat") private var lastExportFormatRaw = ExportFormat.png.rawValue
    @ObservedObject private var updates = VersionReminder.shared
    @AppStorage(ResidentMode.key) private var resident = true

    var body: some View {
        TabView(selection: $page) {
            general
                .tabItem { Label("常规", systemImage: "gearshape") }.tag(0)
            FeatureSettings(store: store)
                .tabItem { Label("快捷键", systemImage: "keyboard") }.tag(1)
            RecordingSettings()
                .tabItem { Label("录屏", systemImage: "record.circle") }.tag(2)
            TranslationSettings()
                .tabItem { Label("翻译", systemImage: "character.bubble") }.tag(3)
        }
        .formStyle(.grouped)
        .toggleStyle(.switch)
        .frame(width: 530)
    }

    private var general: some View {
        Form {
            ScreenshotSettingsSection()
            Section("导出") {
                Picker("默认格式", selection: $lastExportFormatRaw) {
                    Text("PNG（无损）").tag(ExportFormat.png.rawValue)
                    Text("JPEG（体积小）").tag(ExportFormat.jpeg.rawValue)
                }
                Toggle("移除照片元数据", isOn: $state.stripExifOnExport)
                    .help("移除设备型号、拍摄时间和位置等信息")
            }
            Section("软件更新") {
                Picker("自动更新", selection: $updates.mode) {
                    Text("关闭").tag(VersionReminder.Mode.off)
                    Text("仅提醒").tag(VersionReminder.Mode.notify)
                    Text("后台安装").tag(VersionReminder.Mode.install).disabled(!resident)
                }
                .help("后台安装仅在菜单栏常驻且没有编辑、截图或录屏任务时进行")
                .onChange(of: resident) { _, enabled in
                    if !enabled && updates.mode == .install { updates.mode = .notify }
                }
                HStack {
                    Text(updates.status ?? "当前版本  \(UpdateChecker.currentAppVersion)")
                        .foregroundStyle(.secondary).lineLimit(2)
                    Spacer()
                    Button("检查更新…") { updates.checkNow() }.disabled(updates.checking)
                }
            }
        }.frame(height: 454)
    }
}

private struct ScreenshotSettingsSection: View {
    @AppStorage(ResidentMode.key) private var resident = true
    @State private var launchAtLogin = ResidentMode.launchesAtLogin
    @State private var loginError: String?
    @State private var hasPermission = ScreenCapture.hasPermission

    var body: some View {
        Section("启动与后台") {
            Toggle("登录时自动启动", isOn: Binding(
                get: { launchAtLogin },
                set: { on in
                    loginError = ResidentMode.setLaunchesAtLogin(on)
                    launchAtLogin = ResidentMode.launchesAtLogin
                }))
            if let loginError { Text(loginError).foregroundStyle(.red).font(.callout) }
            Toggle("关闭窗口后保留在菜单栏", isOn: $resident)
            LabeledContent("屏幕录制权限") {
                if hasPermission {
                    Label("已允许", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.secondary, .green)
                } else {
                    Button("打开系统设置…") {
                        ScreenCapture.requestPermission()
                        ScreenCapture.openPermissionSettings()
                    }
                }
            }
            if !hasPermission {
                Text("允许后请重新打开应用，才能截图和录屏。")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            hasPermission = ScreenCapture.hasPermission
            launchAtLogin = ResidentMode.launchesAtLogin
        }
    }
}
