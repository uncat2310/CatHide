import MosaicCore
import NaturalLanguage
import SwiftUI
@preconcurrency import Translation

/// One frozen selection. Changing languages reuses OCR, never an earlier translation.
@MainActor
final class InlineTranslation: ObservableObject {
    enum Language: String, CaseIterable, Identifiable {
        var id: String { rawValue }
        case chinese = "zh-Hans", english = "en", japanese = "ja", korean = "ko"
        var name: String {
            switch self {
            case .chinese: "中文"
            case .english: "英语"
            case .japanese: "日语"
            case .korean: "韩语"
            }
        }
    }

    let source: CGImage
    private let service = TranslationService.current
    private let changed: (CGImage?) -> Void
    var showDraft: ((CGImage?) -> Void)?
    private(set) var draft: CGImage?
    private var job: Task<Void, Never>?
    private var painter: Task<Void, Never>?
    private var waiting: Task<Void, Never>?
    private var pending: [String]?
    private var received = 0
    private var painted: [String] = []
    private var blocks: [TranslationBlock] = []
    private var generation = 0
    fileprivate private(set) var sourceLanguage = ""
    private var cache: [Language: [String]] = [:]
    private var pictures: [Language: VisionTranslation] = [:]
    @Published private(set) var target: Language?
    @Published private(set) var status = "正在识别…"
    @Published private(set) var needsDownload = false
    @Published private(set) var retry = false
    private(set) var failureReason = ""
    @Published private(set) var pairs: [(String, String)] = []
    @Published var listVisible = false
    @Published var compare = false
    private(set) var result: CGImage?

    init(image: CGImage, changed: @escaping (CGImage?) -> Void) {
        self.source = image
        self.changed = changed
    }

    func cancel() {
        generation += 1
        job?.cancel()
        job = nil
        stopPreview()
    }

    func start(_ language: Language? = nil) {
        cancel()
        let token = generation
        needsDownload = false
        retry = false
        failureReason = ""
        listVisible = false
        compare = false
        result = nil
        draft = nil
        showDraft?(nil)
        changed(nil)
        pairs = []
        status = blocks.isEmpty ? "正在识别…" : "正在翻译…"
        target = language
        job = Task { [weak self] in
            guard let self else { return }
            do {
                if service.sendsImage {
                    try await translatePicture(language, token: token)
                    return
                }
                if blocks.isEmpty {
                    let reading = try await Reading.recognize(source, table: false)
                    guard generation == token else { return }
                    blocks = reading.translationBlocks
                    guard !blocks.isEmpty else {
                        status = "未识别到文字"
                        return
                    }
                    sourceLanguage = NLLanguageRecognizer.dominantLanguage(for: blocks.map(\.text).joined(separator: "\n"))?.rawValue ?? "en"
                }
                let destination = language ?? (sourceLanguage.hasPrefix("zh") ? .english : .chinese)
                target = destination
                let lines = blocks.map(\.text)
                let values: [String]
                if let known = cache[destination] {
                    values = known
                } else if sourceLanguage.hasPrefix(destination == .chinese ? "zh" : destination.rawValue) {
                    values = lines
                } else if service.provider != .apple {
                    status = "正在翻译…"
                    waiting = Task { [weak self] in
                        try? await Task.sleep(for: .seconds(5))
                        guard !Task.isCancelled, self?.generation == token else { return }
                        self?.status = "等待服务响应…"
                    }
                    let partial: TranslationService.Partial = { [weak self] text in
                        // A single paragraph has no numbered line boundary.
                        guard text.utf8.count >= 12 else { return }
                        self?.preview([text], done: 0, total: 1, token: token)
                    }
                    values = try await service.translate(lines, target: destination.name,
                        progress: progress(for: token), partial: lines.count == 1 ? partial : nil)
                } else if #available(macOS 26, *) {
                    let from = Locale.Language(identifier: sourceLanguage)
                    let to = Locale.Language(identifier: destination.rawValue)
                    let available = await LanguageAvailability().status(from: from, to: to)
                    guard token == generation else { return }
                    guard available == .installed else {
                        needsDownload = available == .supported
                        status = needsDownload ? "需要 Apple 语言包" : "系统不支持这组语言"
                        return
                    }
                    status = "正在翻译…"
                    let session = TranslationSession(installedSource: from, target: to)
                    values = try await SystemTranslation.batch(session, lines, progress: progress(for: token))
                } else if #available(macOS 15, *) {
                    status = "点按以使用系统翻译"
                    needsDownload = true
                    return
                } else {
                    status = "系统翻译需 macOS 15"
                    return
                }
                guard token == generation else { return }
                try await finish(values, destination: destination, token: token)
            } catch {
                guard generation == token, !Task.isCancelled else { return }
                failed(error)
            }
        }
    }

    // Start the model immediately. Local OCR supplies layout only and runs
    // concurrently. No locally recognised text is included in this request.
    private func translatePicture(_ language: Language?, token: Int) async throws {
        let picture: VisionTranslation
        if let language, let known = pictures[language] {
            picture = known
        } else {
            status = "正在识图翻译…"
            let preview: TranslationService.Partial = { [weak self] reply in
                guard let self, generation == token, !blocks.isEmpty, blocks.count <= 128,
                      reply.utf8.count < 32_768 else { return }
                let partial = VisionTranslation(reply, complete: false)
                guard partial.pairs.count > received else { return }
                let matched = partial.aligned(to: blocks)
                let count = matched.compactMap { $0 }.count
                guard count > received else { return }
                self.preview(zip(matched, blocks).map { $0 ?? $1.text }, done: count, total: blocks.count, token: token)
            }
            let image = source, service = self.service
            async let translated = service.translatePicture(image, target: language?.name, partial: preview)
            if blocks.isEmpty {
                let local = try? await Reading.recognize(image, table: false)
                guard token == generation, !Task.isCancelled else { return }
                blocks = local?.translationBlocks ?? []
            }
            picture = try await translated
        }
        guard token == generation, !Task.isCancelled else { return }
        let original = picture.pairs.map(\.source).joined(separator: "\n")
        sourceLanguage = NLLanguageRecognizer.dominantLanguage(for: original)?.rawValue ?? "en"
        let destination = language ?? (sourceLanguage.hasPrefix("zh") ? .english : .chinese)
        target = destination
        pictures[destination] = picture
        let matches = picture.aligned(to: blocks)
        let pairs = picture.pairs.map { ($0.source, $0.translation) }
        guard matches.contains(where: { $0 != nil }) else {
            stopPreview()
            self.pairs = pairs
            status = "请在列表查看译文"
            return
        }
        let values = zip(matches, blocks).map { $0 ?? $1.text }
        try await finish(values, destination: destination, token: token)
        guard token == generation else { return }
        self.pairs = pairs
        if zip(matches, blocks).contains(where: { $0 == nil && $1.text.contains(where: \.isLetter) }) {
            status = "部分译文见列表"
        }
    }

    private func progress(for token: Int) -> TranslationPlan.Progress {
        { [weak self] values, done, total in
            await self?.preview(values, done: done, total: total, token: token)
        }
    }

    private func failed(_ error: Error) {
        stopPreview()
        draft = nil
        showDraft?(nil)
        failureReason = error.localizedDescription
        retry = true
        switch error {
        case let network as URLError where network.code == .timedOut:
            status = "响应超时，重试"
        case TranslationService.Problem.serverBusy:
            status = "服务繁忙，重试"
        case let network as URLError where network.code == .notConnectedToInternet:
            status = "网络已断开，重试"
        default:
            status = blocks.isEmpty ? "识别失败，重试" : "翻译失败，重试"
        }
    }

    private func stopPreview() {
        waiting?.cancel()
        waiting = nil
        painter?.cancel()
        painter = nil
        received = 0
        painted = []
        pending = nil
    }

    // Reading the SSE stream never waits on Core Text. Coalesce bursts and
    // paint only newly completed rows. Final output always uses the source.
    private func preview(_ values: [String], done: Int, total: Int, token: Int) {
        let single = total == 1 && done == 0 && blocks.count == 1
        guard token == generation, !Task.isCancelled, result == nil, values.count == blocks.count,
              single || done > received else { return }
        if waiting != nil {
            waiting?.cancel()
            waiting = nil
            if single { status = "正在翻译…" }
        }
        if !single {
            received = done
            status = "正在翻译 \(done)/\(total)…"
        }
        guard showDraft != nil, source.width <= 12_000_000 / source.height else { return }
        pending = values
        guard painter == nil else { return }
        painter = Task { [weak self] in
            guard let self else { return }
            if painted.isEmpty { painted = blocks.map(\.text) }
            while token == generation, !Task.isCancelled, let next = pending {
                pending = nil
                var delta = blocks.map(\.text)
                var dirty = false
                for i in delta.indices where (single || painted[i] == delta[i]) && next[i] != delta[i] {
                    painted[i] = next[i]
                    delta[i] = next[i]
                    dirty = true
                }
                if dirty, let image = await TranslationLayout.render(delta, blocks: blocks, over: single ? source : (draft ?? source)) {
                    guard token == generation, !Task.isCancelled else { return }
                    draft = image
                    showDraft?(image)
                }
                try? await Task.sleep(for: .milliseconds(single ? 160 : 95))
            }
            if token == generation, !Task.isCancelled { painter = nil }
        }
    }

    private func finish(_ values: [String], destination: Language, token: Int) async throws {
        stopPreview()
        guard values.count == blocks.count, !values.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        else { throw TranslationService.Problem.message("译文不完整") }
        let adjusted = zip(blocks, values).map { $0.preservingCounter(in: $1) }
        cache[destination] = adjusted
        pairs = Array(zip(blocks.map(\.text), adjusted))
        let output = await TranslationLayout.render(adjusted, blocks: blocks, over: source)
        guard token == generation, !Task.isCancelled else { return }
        guard let output else {
            status = "排版失败，请查看列表"
            return
        }
        draft = nil
        result = output
        changed(output)
        status = "按住 \\ 查看原文"
    }
}

/// Hosted inside CapturePanel, never a second translation window.
struct InlineTranslationBar: View {
    @ObservedObject var model: InlineTranslation
    let prepare: () -> Void
    let toggleList: () -> Void
    var inPanel = false

    var body: some View {
        HStack(spacing: 3) {
            Group {
                if model.needsDownload {
                    Button(model.status == "需要 Apple 语言包" ? "下载语言包…" : "使用系统翻译…", action: prepare).buttonStyle(ToolButtonStyle(text: true))
                        .help(model.status)
                } else if model.retry {
                    Button(model.status) { model.start(model.target) }
                        .buttonStyle(ToolButtonStyle(text: true))
                        .help(model.failureReason).accessibilityHint(model.failureReason)
                } else {
                    Text(model.compare ? "原文" : model.status).font(.callout.weight(.medium))
                        .monospacedDigit().lineLimit(1).frame(width: 154)
                }
            }
            .frame(width: 158)
            LiquidGlassSegmentedControl(
                options: InlineTranslation.Language.allCases,
                selection: Binding(get: { model.target ?? .chinese }, set: { language in
                    if language != model.target { model.start(language) }
                }),
                previewWhileDragging: false
            ) { language in
                Text(String(language.name.prefix(1)))
                    .accessibilityLabel("翻译为" + language.name)
                    .help("翻译为" + language.name)
            }
            .frame(width: 136, height: 30)
            .disabled(model.target == nil)
            .padding(.trailing, 4)
            ToolDivider()
            Button("列表", systemImage: "list.bullet", action: toggleList)
                .labelStyle(.iconOnly).buttonStyle(ToolButtonStyle(selected: model.listVisible, side: 32))
                .disabled(model.pairs.isEmpty)
                .help("逐段对照")
        }
        .environment(\.controlActiveState, .active)
        .environment(\.tracksInactivePanel, inPanel)

        .padding(.horizontal, 8).padding(.vertical, 5)
        .background { Capsule().fill(Color(nsColor: .windowBackgroundColor).opacity(0.34)) }
        .floatingGlassCapsule()
    }
}

struct InlinePairList: View {
    @ObservedObject var model: InlineTranslation
    var body: some View {
        VStack(spacing: 6) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(model.pairs.indices, id: \.self) { i in
                        let pair = model.pairs[i]
                        Text(pair.0).foregroundStyle(.secondary)
                        Text(pair.1)
                        Divider()
                    }
                }
            }
            Button("复制译文") { copyText(model.pairs.map(\.1).joined(separator: "\n")) }
        }
        .padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }
}

@available(macOS 15, *)
struct AppleTranslationRequest: View {
    let model: InlineTranslation
    let done: () -> Void

    var body: some View {
        Color.clear.translationTask(source: Locale.Language(identifier: model.sourceLanguage), target: Locale.Language(identifier: model.target?.rawValue ?? "zh-Hans")) { session in
            await model.useSystemSession(session)
            done()
        }
    }
}

extension InlineTranslation {
    @available(macOS 15, *)
    func useSystemSession(_ session: TranslationSession) async {
        guard let target else { return }
        let token = generation
        status = "正在准备系统翻译…"
        needsDownload = false
        do {
            let values = try await SystemTranslation.batch(session, blocks.map(\.text), progress: progress(for: token))
            guard token == generation else { return }
            try await finish(values, destination: target, token: token)
        } catch {
            if token == generation { failed(error) }
        }
    }
}

@available(macOS 15, *)
private enum SystemTranslation {
    static func batch(_ session: TranslationSession, _ lines: [String],
                      progress: TranslationPlan.Progress) async throws -> [String] {
        // The system may return rows out of order. Preserve their source IDs
        // and never treat a short or interrupted batch as an exportable image.
        let requests = lines.enumerated().map {
            TranslationSession.Request(sourceText: $0.element, clientIdentifier: String($0.offset))
        }
        var values = lines
        var ready = Set<Int>()
        for try await response in session.translate(batch: requests) {
            try Task.checkCancellation()
            guard let id = response.clientIdentifier, let index = Int(id), lines.indices.contains(index),
                  ready.insert(index).inserted, !response.targetText.isEmpty else {
                throw TranslationService.Problem.message("译文分段错误")
            }
            values[index] = response.targetText
            if ready.count < lines.count { await progress(values, ready.count, lines.count) }
        }
        guard ready.count == lines.count else { throw TranslationService.Problem.message("译文不完整") }
        return values
    }
}

struct EditorTranslationBar: View {
    @ObservedObject var model: InlineTranslation
    let compare: Bool
    let close: () -> Void
    @State private var requesting = false

    var body: some View {
        HStack(spacing: 12) {
            InlineTranslationBar(model: model, prepare: { requesting = true },
                                 toggleList: { model.listVisible.toggle() })
                .popover(isPresented: $model.listVisible, arrowEdge: .top) {
                    InlinePairList(model: model).frame(width: 320, height: 320)
                }
            Button("关闭翻译", systemImage: "xmark", action: close)
                .labelStyle(.iconOnly)
                .buttonStyle(ToolButtonStyle(side: 42))
                .floatingGlassCircle()
                .help("关闭翻译 (Esc)")
                .keyboardShortcut(.cancelAction)
        }
        .onChange(of: compare) { _, value in model.compare = value }
        .background {
            if #available(macOS 15, *), requesting {
                AppleTranslationRequest(model: model) { requesting = false }
            }
        }
    }
}
