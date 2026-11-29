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

                VStack(alignment: .leading, spacing: 3) {
                    Text("欢迎使用猫猫藏藏")
                        .font(.title3.weight(.semibold))
                    Text("轻量简洁的 macOS 原生图片打码工具")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 14) {
                GuideRow(
                    symbol: "camera.viewfinder",
                    title: "截图（全局快捷键）",
                    detail: "任何软件里按快捷键即可冻结屏幕，拖选区域或单击窗口；选好后可直接用画笔 (P)、箭头 (A，拖动或点两下再右键确认)、马赛克 (M) 快速标注，橡皮擦 (X) 擦掉标注。回车或双击复制到剪贴板，E 送来精修（标注仍可改，按住眼睛看原图），⌘S 保存，Esc 取消。关闭窗口后常驻菜单栏，不占 Dock。",
                    keycaps: [
                        KeyboardShortcuts.getShortcut(for: .screenshot)?.description ?? "未设置",
                        "↩",
                        "E"
                    ]
                )

                GuideRow(
                    symbol: "photo.on.rectangle.angled",
                    title: "导入与粘贴",
                    detail: "拖入图片、PDF 或整个文件夹即可开始（加密 PDF 会先询问密码）；也支持直接粘贴剪贴板截图，完成后可一键返回主页。",
                    keycaps: [
                        shortcutStore.combo(for: .openImage).displayString,
                        shortcutStore.combo(for: .pasteImage).displayString,
                        shortcutStore.combo(for: .closeToHome).displayString
                    ]
                )

                GuideRow(
                    symbol: "paintbrush.pointed",
                    title: "涂抹、框选、画笔、箭头与裁剪",
                    detail: "支持马赛克 / 高斯模糊 / 纯色遮挡三种风格，可用涂抹、框选或橡皮精准处理；画笔和箭头有 6 种常用颜色与细 / 中 / 粗三档，标注总在打码上层；还支持 90° 旋转与自由/比例裁剪。",
                    keycaps: [
                        shortcutStore.combo(for: .toolMosaic).displayString,
                        shortcutStore.combo(for: .toolRectangle).displayString,
                        shortcutStore.combo(for: .toolEraser).displayString,
                        shortcutStore.combo(for: .toolPen).displayString,
                        shortcutStore.combo(for: .toolArrow).displayString
                    ]
                )

                GuideRow(
                    symbol: "text.viewfinder",
                    title: "自动识别隐私信息",
                    detail: "一键找出手机号、地址、姓名、证件号、银行卡、二维码等，先以方框预览；点方框可跳过某一处，确认后一次打码，撤销一次即可全部还原。PDF 可同时处理全部页面。全部在本机完成，不上传。",
                    keycaps: [
                        shortcutStore.combo(for: .autoDetect).displayString
                    ]
                )

                GuideRow(
                    symbol: "hand.draw",
                    title: "缩放、对比原图与多图管理",
                    detail: "滚轮、双指捏合或拖动右下角缩放胶囊均可缩放（放大后多图条自动收成底部胶囊），按住「\\」可随时透视原图对比。",
                    keycaps: [
                        shortcutStore.combo(for: .previousImage).displayString,
                        shortcutStore.combo(for: .nextImage).displayString,
                        "\\"
                    ]
                )

                GuideRow(
                    symbol: "arrow.down.right.and.arrow.up.left",
                    title: "智能压缩",
                    detail: "自动判断是界面截图还是照片：截图保持清晰的无损 PNG（颜色少时换调色板），照片选出看不出差别的最低 JPEG 质量；还可一键缩小一半，直接复制去发消息。",
                    keycaps: [
                        shortcutStore.combo(for: .smartCompress).displayString
                    ]
                )

                GuideRow(
                    symbol: "square.and.arrow.up",
                    title: "单张与批量导出",
                    detail: "导出单张后自动切到下一张未处理图片，也支持一键批量导出。PDF 导出为只含图像的 PDF，被遮住的文字不会留在文件里；也可只导出当前页为 PNG / JPEG。",
                    keycaps: [
                        shortcutStore.combo(for: .exportCurrent).displayString,
                        shortcutStore.combo(for: .batchExport).displayString
                    ]
                )
            }

            Text("提示：跳过或关闭后，可随时在左上角菜单栏「猫猫藏藏 → 使用说明与快捷键」再次查看，或在「设置… (⌘,)」中自定义按键（除截图外都只在应用内生效）。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            Divider()

            HStack {
                if !suppressLaunchGuide || isLaunchPresentation {
                    Button("今后永不提醒") {
                        suppressLaunchGuide = true
                        onClose()
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                }

                Spacer()

                Button("自定义快捷键…") {
                    onClose()
                    DispatchQueue.main.async {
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
