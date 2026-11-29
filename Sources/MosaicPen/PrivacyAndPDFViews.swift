import AppKit
import MosaicCore
import SwiftUI

/// Bottom bar while 自动识别 suggestions are shown: per-kind switches, the effect, cancel / apply.
struct SuggestionPill: View {
    var state: MosaicDocumentState
    let session: MosaicDocumentState.SuggestionSession

    private var docPages: Int { state.pageNumber?.total ?? 0 }
    private var wholeDoc: Bool { docPages > 1 && session.wholeDocument }

    private var applyTitle: String {
        if wholeDoc { return "打码全部页面" }
        return session.pickedCount > 0 ? "打码 \(session.pickedCount) 处" : "未选择"
    }

    var body: some View {
        HStack(spacing: 10) {
            Text("识别到 \(session.list.count) 处")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.primary.opacity(0.85))
                .fixedSize()

            HStack(spacing: 5) {
                ForEach(session.kinds) { kind in
                    let ids = session.ids(of: kind)
                    let on = ids.filter { !session.off.contains($0) }.count
                    SuggestionChip(
                        title: kind.title,
                        count: on > 0 && on < ids.count ? "\(on)/\(ids.count)" : "\(ids.count)",
                        isOn: on > 0
                    ) {
                        state.toggleSuggestions(ids, on: on == 0)
                    }
                    .help(on > 0 ? "这一类全部不打码" : "这一类全部打码")
                }
            }

            if docPages > 1 {
                divider
                SuggestionChip(title: "全部 \(docPages) 页", count: nil, isOn: session.wholeDocument, showsCheck: true) {
                    state.setSuggestionsWholeDocument(!session.wholeDocument)
                }
                .help(session.wholeDocument
                      ? "其余 \(docPages - 1) 页也会自动识别并打码（关掉的类别除外），之后可以逐页检查"
                      : "只打码当前页")
            }

            divider

            LiquidGlassSegmentedControl(
                options: MosaicEffectStyle.allCases,
                selection: Binding(get: { state.effectStyle }, set: { state.setEffectStyle($0) })
            ) { style in
                Text(style.shortTitle)
            }
            .frame(width: 150)
            .help("打码效果")

            divider

            Button("取消") {
                state.cancelSuggestions()
            }
            .buttonStyle(.borderless)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(Color.primary.opacity(0.75))
            .keyboardShortcut(.cancelAction)
            .help("取消 (Esc)")

            Button(applyTitle) {
                Task { await state.applySuggestions() }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .keyboardShortcut(.defaultAction)
            .disabled(session.pickedCount == 0 && !wholeDoc)
            .help("应用 (↩)，撤销一次即可全部还原")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .floatingGlassCapsule()
    }

    private var divider: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.16))
            .frame(width: 1, height: 16)
    }
}

private struct SuggestionChip: View {
    let title: String
    let count: String?
    let isOn: Bool
    var showsCheck = false
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if showsCheck && isOn {
                    Image(systemName: "checkmark")
                        .font(.system(size: 9, weight: .bold))
                }
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                if let count {
                    Text(count)
                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                        .opacity(0.75)
                }
            }
            .foregroundStyle(isOn ? Color.white : Color.primary.opacity(0.7))
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(
                Capsule().fill(isOn ? Color.accentColor : Color.primary.opacity(isHovering ? 0.12 : 0.07))
            )
            .overlay(
                Capsule().strokeBorder(isOn ? Color.clear : Color.primary.opacity(0.18), style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}

/// Asks for the password of an encrypted PDF. The password is used only to open the file.
@MainActor
enum PDFPasswordPrompt {
    static func ask(fileName: String, wrongBefore: Bool) -> String? {
        let alert = NSAlert()
        alert.messageText = wrongBefore ? "密码不正确，请重试" : "「\(fileName)」已加密"
        alert.informativeText = "请输入打开这个 PDF 的密码。密码只用于在本机打开文件，不会保存。"
        alert.alertStyle = wrongBefore ? .warning : .informational
        alert.addButton(withTitle: "打开")
        alert.addButton(withTitle: "跳过此文件")
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = "密码"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return field.stringValue
    }
}

enum PDFExportChoice {
    case wholePDF
    case pagePNG
    case pageJPEG
}

@MainActor
final class PDFExportAccessoryController: NSObject {
    let view: NSView
    private let popup: NSPopUpButton
    private let onChange: (PDFExportChoice) -> Void

    init(pageCount: Int, onChange: @escaping (PDFExportChoice) -> Void) {
        self.onChange = onChange
        popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.addItems(withTitles: [
            "PDF（整个文件，共 \(pageCount) 页）",
            "PNG（仅当前页）",
            "JPEG（仅当前页）",
        ])
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 36))
        let label = NSTextField(labelWithString: "导出为：")
        label.translatesAutoresizingMaskIntoConstraints = false
        popup.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(label)
        container.addSubview(popup)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            label.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            popup.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 8),
            popup.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            popup.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -12),
        ])
        view = container
        super.init()
        popup.target = self
        popup.action = #selector(changed)
    }

    @objc private func changed() {
        switch popup.indexOfSelectedItem {
        case 1: onChange(.pagePNG)
        case 2: onChange(.pageJPEG)
        default: onChange(.wholePDF)
        }
    }
}

/// Colour swatches and 细 / 中 / 粗 for the pen and arrow.
struct InkControls: View {
    @Bindable var state: MosaicDocumentState

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 5) {
                ForEach(InkColor.allCases) { color in
                    InkSwatch(color: color, isSelected: state.inkColor == color) {
                        state.inkColor = color
                    }
                }
            }
            .help("颜色")

            Rectangle()
                .fill(Color.primary.opacity(0.16))
                .frame(width: 1, height: 16)

            LiquidGlassSegmentedControl(
                options: InkWidth.allCases,
                selection: $state.inkWidth
            ) { width in
                HStack(spacing: 4) {
                    Capsule()
                        .frame(width: 12, height: width == .thin ? 1.5 : width == .medium ? 3 : 5)
                    Text(width.title)
                }
            }
            .frame(width: 150)
            .help("线条粗细")
        }
    }
}

private struct InkSwatch: View {
    let color: InkColor
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            let c = color.rgb
            Circle()
                .fill(Color(.sRGB, red: c.r, green: c.g, blue: c.b))
                .overlay(Circle().strokeBorder(Color.primary.opacity(color == .white || color == .black ? 0.35 : 0.12), lineWidth: 0.8))
                .frame(width: 16, height: 16)
                .padding(2.5)
                .overlay(
                    Circle().strokeBorder(Color.accentColor, lineWidth: isSelected ? 2 : 0)
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(color.title)
    }
}

/// 对比原图: hold it in the toolbar to see the original. It is a real button, so if a narrow
/// window moves it into the toolbar's overflow menu, a click there switches comparing on / off
/// instead of showing up greyed out.
struct CompareOriginalButton: View {
    var state: MosaicDocumentState
    @State private var isHolding = false
    /// The click that ends a hold must not also toggle.
    @State private var swallowNextAction = false

    var body: some View {
        Button {
            if swallowNextAction {
                swallowNextAction = false
            } else {
                state.isComparingOriginal.toggle()
            }
        } label: {
            Label("对比原图", systemImage: state.isComparingOriginal ? "eye.fill" : "eye")
                .foregroundStyle(state.isComparingOriginal ? Color.accentColor : Color.primary)
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard !isHolding, !state.isCropping else { return }
                    isHolding = true
                    swallowNextAction = false
                    state.isComparingOriginal = true
                }
                .onEnded { _ in
                    guard isHolding else { return }
                    isHolding = false
                    swallowNextAction = true
                    state.isComparingOriginal = false
                }
        )
        .disabled(state.isCropping)
        .help("按住对比原图（或按住 \\ 键）")
    }
}

/// The 导出 button's popover: 单张, 批量 (with several files open) and 智能压缩.
struct ExportChooser: View {
    var state: MosaicDocumentState
    var shortcutStore: ShortcutStore
    let onExport: () -> Void
    let onBatch: () -> Void
    let onCompress: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ExportChoiceRow(
                symbol: state.currentPDFPage == nil ? "photo" : "doc.richtext",
                title: state.currentPDFPage == nil ? "导出当前图片…" : "导出当前 PDF…",
                detail: "原分辨率，可选 PNG / JPEG",
                shortcut: shortcutStore.combo(for: .exportCurrent).displayString,
                action: onExport
            )
            if state.isMultiImageMode {
                ExportChoiceRow(
                    symbol: "square.stack",
                    title: "批量导出…",
                    detail: "已修改的 \(state.batchExportCount) 个文件一次导出",
                    shortcut: shortcutStore.combo(for: .batchExport).displayString,
                    action: onBatch
                )
                .disabled(state.batchExportCount == 0)
            }
            Divider().padding(.vertical, 3)
            ExportChoiceRow(
                symbol: "arrow.down.right.and.arrow.up.left",
                title: "智能压缩…",
                detail: "自动选格式和质量，复制或保存更小的图",
                shortcut: shortcutStore.combo(for: .smartCompress).displayString,
                action: onCompress
            )
        }
        .padding(6)
        .frame(width: 290)
    }
}

private struct ExportChoiceRow: View {
    let symbol: String
    let title: String
    let detail: String
    let shortcut: String
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 26, height: 26)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 13, weight: .medium))
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 6)
                Text(shortcut)
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.primary.opacity(hovering && isEnabled ? 0.08 : 0))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.45)
        .onHover { hovering = $0 }
    }
}

/// 外观主题: cycles 跟随系统 → 浅色 → 深色.
struct AppearanceToggleButton: View {
    var state: MosaicDocumentState
    @Binding var appearanceRawValue: String

    private var current: AppAppearance { AppAppearance(rawValue: appearanceRawValue) ?? .system }

    var body: some View {
        Button {
            let next = current.next
            appearanceRawValue = next.rawValue
            state.showToast("外观：\(next.title)")
        } label: {
            Label("外观主题", systemImage: current.systemImage)
        }
        .help("当前：\(current.title)（点击切换为\(current.next.title)）")
    }
}
