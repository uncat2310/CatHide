import AppKit
import MosaicCore
import KeyboardShortcuts
import SwiftUI

struct GuideSheetView: View {
    var shortcutStore: ShortcutStore
    @Binding var suppressLaunchGuide: Bool
    let isLaunchPresentation: Bool
    let onClose: () -> Void

    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 52, height: 52)
                    .shadow(color: .black.opacity(0.12), radius: 6, y: 2)

                Text("使用指南")
                    .font(.title2.weight(.semibold))
            }

            Divider()

            VStack(alignment: .leading, spacing: 14) {
                GuideRow(symbol: "camera.viewfinder", title: "截图",
                         detail: "拖选区域或点选窗口，按回车复制。",
                         keycaps: [KeyboardShortcuts.getShortcut(for: .screenshot)?.description ?? "未设置"])
                GuideRow(symbol: "character.bubble", title: "原位翻译",
                         detail: "框选后翻译，按住 \\ 查看原文。",
                         keycaps: [Feature.translate.key.uppercased()])
                GuideRow(symbol: "record.circle", title: "录屏",
                         detail: "录制结束后自动复制 MP4 文件。",
                         keycaps: [Feature.record.key.uppercased()])
                GuideRow(symbol: "arrow.up.and.down.text.horizontal", title: "长截图",
                         detail: "框选要滚动的那一栏。",
                         keycaps: [Feature.scroll.key.uppercased()])
                GuideRow(symbol: "lock.shield", title: "自动打码",
                         detail: "在精修中点按识别框，可跳过该处。",
                         keycaps: [shortcutStore.combo(for: .autoDetect).displayString])
                GuideRow(symbol: "square.and.arrow.up", title: "导出",
                         detail: "PDF 可整份导出，也可只保存当前页图片。",
                         keycaps: [shortcutStore.combo(for: .exportCurrent).displayString])
            }

            Divider()

            HStack {
                if !suppressLaunchGuide || isLaunchPresentation {
                    Button("启动时不再显示") {
                        suppressLaunchGuide = true
                        onClose()
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                }

                Spacer()

                Button("快捷键设置…") {
                    onClose()
                    DispatchQueue.main.async {
                        UserDefaults.standard.set(1, forKey: "settings.pane")
                        openSettings()
                    }
                }
                .buttonStyle(.bordered)

                Button("关闭") {
                    onClose()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 500)
    }
}

private struct GuideRow: View {
    let symbol: String
    let title: String
    let detail: String
    let keycaps: [String]

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 26, height: 26)
                .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 7))

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.callout.weight(.semibold))

                    Spacer(minLength: 4)

                    HStack(spacing: 4) {
                        ForEach(keycaps, id: \.self) { cap in
                            Text(cap)
                                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                                .foregroundStyle(Color.primary.opacity(0.78))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .fill(Color.primary.opacity(0.07))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                                )
                        }
                    }
                }

                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
