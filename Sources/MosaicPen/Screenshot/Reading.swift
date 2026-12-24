import MosaicCore
import NaturalLanguage
import SwiftUI
@preconcurrency import Translation
import UniformTypeIdentifiers

struct Reading: Sendable {
    typealias Line = RecognizedPage.Line
    var lines: [Line] = []
    var codes: [String] = []
    var rows: [[String]] = []
    var provider = "本机 · PaddleOCR"
    var review: [TableCell: String] = [:]

    static func recognize(_ image: CGImage, table: Bool) async throws -> Reading {
        let page = try await DetectionService.shared.read(image, table: table)
        var result = Reading(lines: page.lines, codes: page.codes, rows: page.rows, review: page.review)
        if !ResultLayout.isTable(page.rows) {
            // Picker, clipboard and translation must agree on whether this is a table.
            result.rows = []
            result.review = [:]
            result.lines = TranslationBlock.cleanLabels(page.lines.map {
                TranslationBlock(text: $0.text, rect: $0.rect)
            }).map { Line(text: $0.text, rect: $0.rect) }
        }
        return result
    }

    var translationBlocks: [TranslationBlock] {
        TranslationBlock.prose(lines.map { TranslationBlock(text: $0.text, rect: $0.rect) })
    }

}

struct ReadingView: View {
    let image: CGImage?
    var scale: CGFloat = 1
    var initial = ""
    var resize: ((CGSize) -> Void)? = nil
    var pin: ((Bool) -> Void)? = nil
    let close: () -> Void

    @State private var reading = Reading()
    @State private var text = ""
    @State private var table = false
    @State private var hasTable = false
    @State private var busy = true
    @State private var status = ""
    @State private var translating = false
    @State private var result = ""
    @State private var target = InlineTranslation.Language.chinese
    @State private var revision = 0
    @State private var copied = false
    @State private var needsAccessibility = false
    private let service = TranslationService.current
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VStack(spacing: 9) {
            ResultHeader(title: translating || image == nil ? "翻译" : "识别结果",
                         symbol: translating || image == nil ? "character.bubble" : "text.viewfinder",
                         pin: pin, close: close)
                .foregroundStyle(Color(nsColor: .labelColor))
                .help(translating ? service.provider.rawValue : reading.provider)
            if !translating, hasTable {
                Picker("识别结果", selection: $table) {
                    Text("文字").tag(false)
                    Text("表格").tag(true)
                }.labelsHidden().pickerStyle(.segmented)
            }
            if !status.isEmpty {
                HStack {
                    if busy { ProgressView().controlSize(.small) }
                    Text(status).foregroundStyle(.secondary).lineLimit(3).help(status)
                    Spacer()
                }
            }
            if needsAccessibility && text.isEmpty {
                Button("启用划词翻译…", action: ScreenCapture.openAccessibilitySettings)
                    .help("在「\(ScreenCapture.accessibilityPane)」中允许 \(ScreenCapture.permissionAppName)，再选词翻译")
                    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                        needsAccessibility = !AXIsProcessTrusted()
                    }
            }
            if table {
                TableEditor(rows: $reading.rows, review: reading.review)
            } else if busy && !translating {
                Spacer()
            } else {
                editor($text, name: translating ? "原文" : "识别文字")
                if translating {
                    Divider()
                    editor($result, name: "译文")
                } else if !reading.codes.isEmpty {
                    ScrollView {
                        ForEach(reading.codes.indices, id: \.self) { i in
                            let code = reading.codes[i]
                            HStack {
                                Image(systemName: "qrcode")
                                Text(code).lineLimit(2).textSelection(.enabled)
                                Spacer()
                                Button("复制") { copyText(code) }
                                if let url = URL(string: code), ["https", "http"].contains(url.scheme?.lowercased() ?? "") {
                                    Link("打开", destination: url)
                                }
                            }
                        }
                    }.frame(maxHeight: 76)
                }
                HStack(spacing: 6) {
                    if translating {
                        if image != nil {
                            Button("返回", systemImage: "chevron.backward") {
                                translating = false
                                revision = 0
                                status = ""
                                busy = false
                                copied = false
                                fit()
                            }.labelStyle(.iconOnly).help("返回识别结果")
                        }
                        Picker("译为", selection: Binding(get: { target }, set: { language in
                            guard target != language else { return }
                            target = language
                            translate()
                        })) {
                            ForEach(InlineTranslation.Language.allCases) { lang in Text(lang.name).tag(lang) }
                        }.labelsHidden().fixedSize()
                    }
                    Spacer()
                    Button(translating && !submitted.isEmpty && input == submitted ? "重译" : "翻译") { translate() }
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(input.isEmpty || (busy && input == submitted))
                        .help("翻译 (⌘↩)")
                    Button(copied ? "已复制" : translating ? "复制译文" : "复制文字") {
                        copyText(translating ? result : text)
                        copied = true
                    }.buttonStyle(.borderedProminent)
                        .disabled(translating ? result.isEmpty || busy : text.isEmpty)
                }
            }
        }
        .padding(14).frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor).opacity(solid || contrast == .increased ? 1 : 0.62))
        }
        .floatingGlassRoundedRect(cornerRadius: 20)
        .onChange(of: table) { _, _ in fit() }
        .onChange(of: text) { _, _ in copied = false }
        .onChange(of: result) { _, _ in copied = false }
        .task(id: copied) {
            if copied {
                try? await Task.sleep(for: .seconds(1.3))
                if !Task.isCancelled { copied = false }
            }
        }
        .task { await load() }
        .task(id: revision) {
            guard translating, revision > 0, service.provider != .apple else { return }
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled, busy, result.isEmpty { status = "等待服务响应…" }
        }
        .background {
            if translating, revision > 0 {
                TextRequest(text: submitted, target: target, service: service) { value, error, complete in
                    result = value
                    status = error
                    busy = !complete
                }.id(revision)
            }
        }
    }

    @State private var submitted = ""
    private var input: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func translate() {
        guard !input.isEmpty else { return }
        submitted = input
        translating = true
        copied = false
        busy = true
        status = "正在翻译…"
        result = ""
        revision += 1
        fit()
    }

    private func editor(_ value: Binding<String>, name: String) -> some View {
        TextEditor(text: value).font(.body).scrollContentBackground(.hidden)
            .accessibilityLabel(name).padding(6)
            .background(.background.opacity(0.56), in: RoundedRectangle(cornerRadius: 10))
    }

    private func fit() {
        // Use the editor's actual wrap width. A character count overestimates
        // short Latin lines and underestimates wide glyphs.
        let body = (String(text.prefix(2048)) as NSString).boundingRect(
            with: CGSize(width: 310, height: 320), options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: NSFont.preferredFont(forTextStyle: .body)]).height
        let chrome: CGFloat = 110 + (hasTable ? 32 : 0) + (status.isEmpty ? 0 : 26)
        let height = max(192, min(412, chrome + ceil(body))) + (reading.codes.isEmpty ? 0 : 80)
        resize?(table ? ResultLayout.tableSize(rows: reading.rows.count, columns: reading.rows.first?.count ?? 0,
                                               hasNote: !reading.review.isEmpty || !status.isEmpty)
                : CGSize(width: 366, height: translating ? 338 : height))
    }

    private func load() async {
        guard let image else {
            text = initial
            translating = true
            busy = false
            if initial.isEmpty {
                needsAccessibility = !AXIsProcessTrusted()
                status = needsAccessibility ? "" : "未读到选区，可粘贴后按 ⌘↩"
            }
            else {
                // The picker is not mounted yet. Start the first request here,
                // including when a Chinese selection changes the target to English.
                target = language(for: text)
                translate()
            }
            return
        }
        status = "正在识别…"
        defer { busy = false; fit() }
        do {
            // AI reads the selection directly while the local worker finds
            // QR codes and checks the grid. Never upload a second time.
            async let local = Reading.recognize(image, table: true)
            var remote: [[String]]?
            if service.sendsImage {
                status = "正在识图…"
                remote = try? await service.recognize(image)
            }
            try Task.checkCancellation()
            var value: Reading
            do { value = try await local }
            catch {
                guard remote != nil else { throw error }
                value = Reading()
            }
            status = ""
            if let rows = remote, rows.count >= value.rows.count,
               (rows.first?.count ?? 0) >= (value.rows.first?.count ?? 0) {
                value.rows = rows
                value.review = [:]
                value.provider = service.model
                status = service.model
            } else if service.sendsImage {
                status = remote == nil ? "AI 识图失败，已用本机识别" : "已保留本机表格"
            }
            let plain = value.rows.isEmpty
                ? value.lines.map(\.text).joined(separator: "\n")
                : value.rows.map { $0.joined(separator: "\t") }.joined(separator: "\n")
            try Task.checkCancellation()
            text = plain
            target = language(for: text)
            reading = value
            hasTable = ResultLayout.isTable(value.rows)
            table = hasTable
            if plain.isEmpty && value.codes.isEmpty && !table { status = "未识别到内容" }
        } catch { status = error.localizedDescription }
    }

    private func language(for text: String) -> InlineTranslation.Language {
        NLLanguageRecognizer.dominantLanguage(for: text)?.rawValue.hasPrefix("zh") == true ? .english : .chinese
    }
}

private struct TextRequest: View {
    let text: String
    let target: InlineTranslation.Language
    let service: TranslationService
    let output: @MainActor @Sendable (String, String, Bool) -> Void
    var body: some View {
        if service.provider == .apple {
            if #available(macOS 15, *) {
                Color.clear.translationTask(source: nil, target: Locale.Language(identifier: target.rawValue)) { session in
                    do {
                        let value = try await session.translate(text).targetText
                        if !Task.isCancelled { output(value, "", true) }
                    } catch { if !Task.isCancelled { output("", error.localizedDescription, true) } }
                }
            } else {
                Color.clear.onAppear { output("", "系统翻译需要 macOS 15", true) }
            }
        } else {
            Color.clear.task {
                do {
                    let values = try await service.translate([text], target: target.name, partial: { partial in
                        if !Task.isCancelled { output(partial, "", false) }
                    })
                    if !Task.isCancelled { output(values.first ?? "", "", true) }
                } catch { if !Task.isCancelled { output("", error.localizedDescription, true) } }
            }
        }
    }
}

struct TableEditor: View {
    @Binding var rows: [[String]]
    let review: [TableCell: String]
    @FocusState private var focused: TableCell?
    @State private var copied = false

    private func hint(_ position: TableCell) -> String {
        if let original = review[position], original != rows[position.row][position.column] {
            return "原识别为「\(original)」，请核对"
        }
        return "请核对相似的数字和字母"
    }

    private func cell(_ position: TableCell, width: CGFloat, proxy: ScrollViewProxy) -> some View {
        let r = position.row, c = position.column
        return TextField("", text: $rows[r][c])
            .textFieldStyle(.plain)
            .padding(.horizontal, 6)
            .frame(width: width, height: 25, alignment: .leading)
            .background(Color(nsColor: .textBackgroundColor).opacity(0.82),
                        in: RoundedRectangle(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(focused == position ? Color.accentColor : Color(nsColor: .separatorColor),
                                  lineWidth: focused == position ? 2 : 0.5)
                    .allowsHitTesting(false)
            }
            .help(rows[r][c])
            .onChange(of: rows[r][c]) { copied = false }
            .id(position)
            .focused($focused, equals: position)
            .accessibilityLabel("第 \(r+1) 行，第 \(c+1) 列")
            .accessibilityHint(review[position] != nil ? hint(position) : "")
            .onKeyPress(keys: [.return, .tab], phases: .down) { key in
                guard key.modifiers.intersection([.command, .option, .control]).isEmpty,
                      (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true,
                      let next = position.next(horizontal: key.key == .tab, backwards: key.modifiers.contains(.shift),
                                               rows: rows.count, columns: rows[r].count) else { return .ignored }
                proxy.scrollTo(next)
                DispatchQueue.main.async { focused = next }
                return .handled
            }
            .overlay(alignment: .topTrailing) {
                if review[position] != nil {
                    Image(systemName: "exclamationmark.triangle.fill").font(.caption2)
                        .foregroundStyle(.orange).padding(2).help(hint(position))
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
    }

    var body: some View {
        GeometryReader { bounds in
            let width = ResultLayout.columnWidth(rows.first?.count ?? 0, available: bounds.size.width)
            ScrollViewReader { proxy in
                ScrollView([.horizontal, .vertical]) {
                    LazyVStack(spacing: 3) {
                        ForEach(rows.indices, id: \.self) { r in
                            HStack(spacing: 3) {
                                Text("\(r+1)").font(.callout.monospacedDigit())
                                    .foregroundStyle(Color(nsColor: .secondaryLabelColor)).frame(width: 30)
                                    .accessibilityHidden(true)
                                ForEach(rows[r].indices, id: \.self) { c in
                                    cell(TableCell(r, c), width: width, proxy: proxy)
                                }
                            }
                        }
                    }
                }
            }
        }
        if let focused, rows.indices.contains(focused.row), rows[focused.row].indices.contains(focused.column),
           review[focused] != nil {
            Label(hint(focused), systemImage: "exclamationmark.triangle")
                .font(.callout).foregroundStyle(.secondary)
        }
        HStack {
            Text("\(rows.count) 行 × \(rows.first?.count ?? 0) 列")
                .font(.caption.monospacedDigit()).foregroundStyle(Color(nsColor: .secondaryLabelColor))
            Spacer()
            Button("导出 XLSX…") {
                let parent = NSApp.keyWindow as? ResultPanel
                parent?.choosingFile = true
                defer { parent?.choosingFile = false; parent?.makeKey() }
                let panel = NSSavePanel()
                panel.nameFieldStringValue = "识别表格.xlsx"
                panel.allowedContentTypes = [UTType(filenameExtension: "xlsx") ?? .data]
                if panel.runModal() == .OK, let url = panel.url {
                    do { try Workbook.data(rows).write(to: url, options: .atomic) } catch {
                        NSApp.presentError(error)
                    }
                }
            }
            Button(copied ? "已复制" : "复制表格") {
                let table = Workbook.clipboard(rows)
                let board = NSPasteboard.general
                board.clearContents()
                board.setString(table.html, forType: .html)
                board.setString(table.text, forType: .tabularText)
                copied = board.setString(table.text, forType: .string)
            }
            .buttonStyle(.borderedProminent)
            .task(id: copied) {
                guard copied else { return }
                try? await Task.sleep(for: .seconds(1.3))
                if !Task.isCancelled { copied = false }
            }
        }.disabled(rows.isEmpty)
    }
}
