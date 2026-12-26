import AppKit
import KeyboardShortcuts
import MosaicCore
import SwiftUI

struct GuideSheetView: View {
    var shortcutStore: ShortcutStore
    @Binding var suppressLaunchGuide: Bool
    let onClose: () -> Void

    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("使用指南", systemImage: "book").font(.title2.bold())
            Divider()
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 9) {
                row("camera.viewfinder", "截图", "拖选区域或点选窗口，回车复制",
                    KeyboardShortcuts.getShortcut(for: .screenshot)?.description ?? "未设置")
                row("pencil.tip", "标注", "B 画笔　V 箭头　M 打码笔　X 橡皮擦", "")
                row("slider.horizontal.3", "粗细", "滚动或按方括号调节", "[  ]")
                row("arrow.up.right", "箭头", "按住切换直线和弧线", "Shift")
                row(Feature.redact.icon, Feature.redact.title, "精修时可逐项确认", Feature.redact.key.uppercased())
                row(Feature.ocr.icon, Feature.ocr.title, "复制文字或导出表格", Feature.ocr.key.uppercased())
                row(Feature.translate.icon, Feature.translate.title, "按住 \\ 查看原文", Feature.translate.key.uppercased())
                row("character.cursor.ibeam", "划词翻译", "选中文字后按快捷键",
                    KeyboardShortcuts.getShortcut(for: .translateSelection)?.description ?? "未设置")
                row(Feature.palette.icon, Feature.palette.title, "查看主色或点选像素", Feature.palette.key.uppercased())
                row(Feature.pin.icon, Feature.pin.title, "将选区置顶显示", Feature.pin.key.uppercased())
                row(Feature.scroll.icon, "长截图", "只框选要滚动的一栏", Feature.scroll.key.uppercased())
                row(Feature.record.icon, "录屏", "可录全屏、窗口或选区", Feature.record.key.uppercased())
                row(Feature.edit.icon, Feature.edit.title, "继续裁剪、标注或打码", Feature.edit.key.uppercased())
                row("square.and.arrow.up", "导出", "保存图片或整份 PDF",
                    shortcutStore.combo(for: .exportCurrent).displayString)
            }
            Divider()
            HStack {
                Toggle("启动时显示指南", isOn: Binding(
                    get: { !suppressLaunchGuide }, set: { suppressLaunchGuide = !$0 }
                ))
                Spacer()
                Button("快捷键设置…") {
                    onClose()
                    DispatchQueue.main.async {
                        UserDefaults.standard.set(1, forKey: "settings.pane")
                        openSettings()
                    }
                }
                Button("关闭", action: onClose)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 478)
        .onExitCommand(perform: onClose)
    }

    private func row(_ icon: String, _ title: String, _ hint: String, _ key: String) -> some View {
        GridRow {
            Image(systemName: icon).foregroundStyle(.tint)
                .frame(width: 20, height: 20).accessibilityHidden(true)
            Text(title).fontWeight(.medium)
            Text(hint).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            Text(key).monospacedDigit().fontWeight(.medium)
                .gridColumnAlignment(.trailing)
                .fixedSize()
        }
        .accessibilityElement(children: .combine)
    }
}
