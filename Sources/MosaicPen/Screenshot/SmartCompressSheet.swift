import AppKit
import MosaicCore
import SwiftUI
import UniformTypeIdentifiers

/// 智能压缩: shows what the current image (with its masks) compresses to, then copies or saves it.
struct SmartCompressSheet: View {
    var state: MosaicDocumentState
    @Environment(\.dismiss) private var dismiss
    @AppStorage("catHide.compressHalveSize") private var halveSize = false

    @State private var rendered: CGImage?
    @State private var results: [Bool: SmartCompressor.Result] = [:]
    @State private var isWorking = true
    @State private var failed = false

    private var result: SmartCompressor.Result? { results[halveSize] }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.right.and.arrow.up.left")
                    .foregroundStyle(Color.accentColor)
                Text("智能压缩")
                    .font(.headline)
            }

            Group {
                if let result {
                    summary(result)
                } else if failed {
                    Text("这张图片无法压缩。")
                        .foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在比较不同格式和质量…")
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 86, alignment: .leading)
                }
            }

            Toggle(isOn: $halveSize) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("尺寸缩小一半")
                    Text(halveHint)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.checkbox)
            .onChange(of: halveSize) { _, _ in compute() }

            HStack {
                Text("打码会先合成到图片里，原文件不会被修改。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("保存…") { save() }
                    .disabled(result == nil)
                Button("复制") { copy() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(result == nil)
            }
        }
        .padding(20)
        .frame(width: 460)
        .onAppear {
            rendered = state.renderFinalImage()
            compute()
        }
    }

    private var halveHint: String {
        guard let rendered else { return "" }
        return "\(rendered.width) × \(rendered.height) → \(rendered.width / 2) × \(rendered.height / 2)，Retina 截图发聊天时看起来差不多，体积明显更小"
    }

    @ViewBuilder
    private func summary(_ r: SmartCompressor.Result) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(Self.bytes(r.originalBytes))
                    .font(.system(size: 15, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .strikethrough(r.savedFraction > 0.01)
                Image(systemName: "arrow.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(Self.bytes(r.bytes))
                    .font(.system(size: 22, weight: .semibold).monospacedDigit())
                if r.savedFraction > 0.01 {
                    Text("−\(Int((r.savedFraction * 100).rounded()))%")
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.green))
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                GridRow {
                    Text("识别为").foregroundStyle(.secondary)
                    Text(r.content.title)
                }
                GridRow {
                    Text("格式").foregroundStyle(.secondary)
                    Text(r.format.title)
                }
                GridRow {
                    Text("尺寸").foregroundStyle(.secondary)
                    Text("\(r.width) × \(r.height)")
                }
            }
            .font(.system(size: 12.5))
            Text(reason(r))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, minHeight: 86, alignment: .leading)
    }

    private func reason(_ r: SmartCompressor.Result) -> String {
        switch r.format {
        case .png: "文字和界面用 JPEG 会出现毛边，所以保持无损 PNG。"
        case .pngPalette: "图片颜色很少，换成调色板 PNG，画面完全不变。"
        case .jpeg: "已选出看不出差别的最低质量；照片用 JPEG 体积小得多。"
        }
    }

    private func compute() {
        let halve = halveSize
        guard results[halve] == nil, let rendered else { return }
        isWorking = true
        Task {
            let r = await Task.detached(priority: .userInitiated) {
                SmartCompressor.compress(rendered, halveSize: halve)
            }.value
            if let r { results[halve] = r } else { failed = true }
            isWorking = false
        }
    }

    private var baseName: String {
        let stem = (state.fileName as NSString).deletingPathExtension
        return stem.isEmpty ? "图片" : stem
    }

    private func copy() {
        guard let result else { return }
        if ScreenshotOutput.copyCompressed(result, baseName: baseName) {
            state.showToast("已复制压缩后的图片（\(Self.bytes(result.bytes))）")
        }
        dismiss()
    }

    private func save() {
        guard let result else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [result.format.utType]
        panel.nameFieldStringValue = "\(baseName)（压缩）.\(result.format.fileExtension)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try result.data.write(to: url, options: .atomic)
            state.markCurrentExported()
            state.showToast("已保存（\(Self.bytes(result.bytes))）")
            dismiss()
        } catch {
            state.errorMessage = "保存失败：\(error.localizedDescription)"
        }
    }

    static func bytes(_ n: Int) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = [.useKB, .useMB]
        return f.string(fromByteCount: Int64(n))
    }
}

/// Presents the sheet from the toolbar button or the menu command.
struct SmartCompressHost: ViewModifier {
    var state: MosaicDocumentState
    @Binding var isPresented: Bool

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $isPresented) {
                SmartCompressSheet(state: state)
            }
            .onReceive(NotificationCenter.default.publisher(for: .catHideSmartCompress)) { _ in
                if state.hasImage && !state.isCropping {
                    isPresented = true
                }
            }
    }
}
