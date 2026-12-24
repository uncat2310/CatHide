import AppKit
import KeyboardShortcuts
import MosaicCore
import SwiftUI

extension ShortcutCombo {
    var hintSuffix: String { key.isEmpty ? "" : " (\(displayString))" }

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
    @ViewBuilder func applyShortcut(_ combo: ShortcutCombo) -> some View {
        if combo.key.isEmpty { self }
        else { keyboardShortcut(combo.keyEquivalent, modifiers: combo.eventModifiers) }
    }
}

/// Use the library's recorder, including its system shortcut validation and
/// keyboard navigation. Backspace clears the binding without a trailing control.
struct GlobalShortcutField: NSViewRepresentable {
    let name: KeyboardShortcuts.Name
    var changed: () -> Void = {}

    // RecorderCocoa implements Delete by calling cancelButtonCell.performClick.
    // The standard button cannot be clicked when its rect is empty.
    final class KeyCell: NSSearchFieldCell {
        private final class ClearKey: NSButtonCell {
            override func performClick(_ sender: Any?) {
                guard let field = sender as? KeyboardShortcuts.RecorderCocoa,
                      !field.stringValue.isEmpty else { return }
                field.stringValue = ""
                field.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
            }
        }

        private let clearKey = ClearKey()
        override var cancelButtonCell: NSButtonCell? {
            get { clearKey }
            set { super.cancelButtonCell = nil }
        }

        override func cancelButtonRect(forBounds rect: NSRect) -> NSRect { .zero }
    }

    func makeNSView(context: Context) -> KeyboardShortcuts.RecorderCocoa {
        let field = KeyboardShortcuts.RecorderCocoa(for: name) { _ in changed() }
        let cell = KeyCell(textCell: field.stringValue)
        cell.alignment = .center
        cell.searchButtonCell = nil
        cell.isEditable = true
        cell.isBezeled = true
        cell.bezelStyle = .roundedBezel
        cell.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        cell.placeholderString = "未设置"
        field.cell = cell
        field.toolTip = "按新键替换，⌫ 清空，Esc 取消"
        let other: KeyboardShortcuts.Name = name == .screenshot ? .translateSelection : .screenshot
        field.validateShortcut = { value in
            value == KeyboardShortcuts.getShortcut(for: other)
                ? .disallow(reason: "已用于另一项快捷键") : .allow
        }
        return field
    }

    func updateNSView(_ field: KeyboardShortcuts.RecorderCocoa, context: Context) {
        if field.shortcutName != name { field.shortcutName = name }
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
            Section("启动与权限") {
                StartupToggles()
                ScreenPermissionRow()
                AccessibilityPermissionRow()
            }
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
        }.frame(height: 496)
    }
}
