import CryptoKit
import MosaicCore
import NaturalLanguage
import Security
import SwiftUI

/// Only completed Index-Translate batches can be reused across selections. The
/// digest covers the target language, line order and exact text sent. No bitmap,
/// source string, custom endpoint or credential is held here.
actor RecentTranslations {
    typealias Key = SHA256.Digest
    static let shared = RecentTranslations()
    private var replies: [Key: (expiry: ContinuousClock.Instant, lines: [String])] = [:]

    func lookup(_ key: Key, now: ContinuousClock.Instant = .now) -> [String]? {
        guard let hit = replies[key], hit.expiry > now else { return nil }
        return hit.lines
    }

    func store(_ lines: [String], for key: Key) {
        guard !Task.isCancelled, !lines.isEmpty, lines.count <= 128,
              lines.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
              lines.reduce(0, { $0 + $1.utf8.count }) <= 16_384 else { return }
        if replies.isEmpty {
            Task {
                while let next = replies.values.map(\.expiry).min() {
                    try? await Task.sleep(until: next, clock: .continuous)
                    replies = replies.filter { $0.value.expiry > .now }
                }
            }
        } else if replies.count == 4, replies[key] == nil,
                  let oldest = replies.min(by: { $0.value.expiry < $1.value.expiry }) {
            replies.removeValue(forKey: oldest.key)
        }
        replies[key] = (.now + .seconds(45), lines)
    }
}

struct TranslationService: Sendable {
    enum Problem: LocalizedError {
        case message(String)
        case serverBusy
        var errorDescription: String? {
            switch self {
            case .message(let text): text
            case .serverBusy: "翻译服务暂不可用"
            }
        }
    }
    enum Provider: String, CaseIterable {
        case index = "哔哩哔哩 Index-Translate"
        case apple = "Apple 翻译"
        case custom = "自定义 OpenAI 兼容接口"

        static func preferred(in defaults: UserDefaults) -> Self {
            defaults.string(forKey: "translate.provider").flatMap(Self.init(rawValue:)) ?? .index
        }
    }
    static let endpoints = [
        ("Ollama", "http://localhost:11434/v1"),
        ("LM Studio", "http://localhost:1234/v1"),
        ("DeepSeek", "https://api.deepseek.com"),
        ("通义千问", "https://dashscope.aliyuncs.com/compatible-mode/v1"),
        ("Kimi", "https://api.moonshot.cn/v1"),
        ("智谱 GLM", "https://open.bigmodel.cn/api/paas/v4"),
        ("豆包", "https://ark.cn-beijing.volces.com/api/v3"),
        ("硅基流动", "https://api.siliconflow.cn/v1"),
        ("OpenAI", "https://api.openai.com/v1"),
        ("OpenRouter", "https://openrouter.ai/api/v1"),
    ]

    var provider = Provider.index
    var base = "http://localhost:11434/v1"
    var model = ""
    var vision = false
    var thinking = false
    static var current: Self {
        let d = UserDefaults.standard
        return Self(
            provider: .preferred(in: d),
            base: d.string(forKey: "translate.url") ?? "http://localhost:11434/v1",
            model: d.string(forKey: "translate.model") ?? "", vision: d.bool(forKey: "translate.vision"),
            thinking: d.bool(forKey: "translate.thinking"))
    }
    var sendsImage: Bool { provider == .custom && vision }
    private var account: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.local.cathide.translation", kSecAttrAccount as String: base,
        ]
    }
    func save(secret: String, remove: Bool) throws {
        if provider == .custom {
            _ = try endpoint("models")
            if remove {
                let status = SecItemDelete(account as CFDictionary)
                guard status == errSecSuccess || status == errSecItemNotFound else {
                    throw Problem.message("钥匙串删除失败")
                }
            } else if !secret.isEmpty {
                let fields = [kSecValueData as String: Data(secret.utf8)]
                var status = SecItemUpdate(account as CFDictionary, fields as CFDictionary)
                if status == errSecItemNotFound {
                    status = SecItemAdd(account.merging(fields) { _, new in new } as CFDictionary, nil)
                }
                guard status == errSecSuccess else { throw Problem.message("钥匙串保存失败") }
            }
        }
        let d = UserDefaults.standard
        d.set(provider.rawValue, forKey: "translate.provider")
        d.set(base, forKey: "translate.url")
        d.set(model, forKey: "translate.model")
        d.set(vision, forKey: "translate.vision")
        d.set(thinking, forKey: "translate.thinking")
    }
    func endpoint(_ path: String) throws -> URL {
        let address = provider == .index ? "https://index-translate.bilibili.com/v1" : base
        guard let url = URL(string: address), let host = url.host?.lowercased(), !host.isEmpty, url.user == nil,
            url.password == nil, url.query == nil, url.fragment == nil,
            url.scheme == "https" || (url.scheme == "http" && ["localhost", "127.0.0.1", "[::1]"].contains(host))
        else { throw Problem.message("请输入 HTTPS 地址，本机服务可用 http://localhost") }
        return url.appendingPathComponent(path)
    }
    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) { completionHandler(nil) }
    }
    // Reuse the TLS connection for consecutive batches, but never persist
    // OCR, request bodies, account cookies or responses to disk.
    private static let transport: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }()

    private func makeRequest(_ path: String, body: [String: Any]? = nil) throws -> URLRequest {
        var request = URLRequest(url: try endpoint(path), timeoutInterval: 60)
        if provider == .custom {
            var value: CFTypeRef?
            let status = SecItemCopyMatching(
                account.merging([kSecReturnData as String: true]) { _, new in new } as CFDictionary, &value)
            if status == errSecSuccess, let data = value as? Data, let key = String(data: data, encoding: .utf8) {
                let token = key.hasPrefix("Bearer ") ? String(key.dropFirst(7)) : key
                request.setValue("Bearer " + token.trimmingCharacters(in: .whitespacesAndNewlines), forHTTPHeaderField: "Authorization")
            } else if status != errSecItemNotFound {
                throw Problem.message("无法读取钥匙串")
            }
        }
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return request
    }

    func models() async throws -> [String] {
        let (data, response) = try await Self.transport.data(for: makeRequest("models"))
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw Problem.message("请求失败，HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)") }
        return (json["data"] as? [[String: Any]])?.compactMap { $0["id"] as? String }.sorted() ?? []
    }
    typealias Partial = @MainActor @Sendable (String) -> Void
    private typealias LineUpdate = @Sendable (String) async -> Void
    private func chat(_ prompt: String, image: Data?, partial: Partial? = nil, onLine: LineUpdate? = nil) async throws -> String {
        let name = provider == .index ? "Index-Translate-35B-A3B" : model
        guard !name.isEmpty else { throw Problem.message("请输入模型名称") }
        var message: [String: Any] = ["role": "user", "content": prompt]
        if sendsImage, let image {
            message["content"] =
                [
                    ["type": "text", "text": prompt],
                    [
                        "type": "image_url",
                        "image_url": ["url": "data:image/png;base64," + image.base64EncodedString()],
                    ],
                ] as [[String: Any]]
        }
        let stream = provider == .index || partial != nil || onLine != nil
        var body: [String: Any] = ["model": name, "stream": stream, "messages": [message]]
        if provider == .index || thinking { body["enable_thinking"] = provider == .custom && thinking }
        if provider == .index {
            body["max_tokens"] = prompt.count < 700 ? 2048 : 4096
            body["temperature"] = 0
        }
        var request = try makeRequest("chat/completions", body: body)
        request.timeoutInterval = 90
        do {
            return try await withGatewayRetry {
                try await response(request, partial: partial, onLine: onLine)
            }
        } catch Unsupported.streaming where stream && provider == .custom {
            // Retry only if a custom endpoint explicitly rejected streaming.
            // Never replay a successful request or a broken stream.
            try Task.checkCancellation()
            body["stream"] = false
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            return try await response(request, partial: nil, onLine: nil)
        }
    }

    private enum Unsupported: Error { case streaming }

    enum GatewayTimeout: Error { case noResponse }

    // HTTP 408/504 arrives before the first translated byte. Let the other
    // batches continue streaming. Never replay a partial stream or a paid API.
    func withGatewayRetry(_ send: () async throws -> String) async throws -> String {
        for attempt in 0...1 {
            try Task.checkCancellation()
            do { return try await send() }
            catch is GatewayTimeout {
                guard provider == .index, attempt == 0 else { break }
                try await Task.sleep(for: .milliseconds(350))
            }
        }
        throw URLError(.timedOut)
    }

    private func response(_ request: URLRequest, partial: Partial?, onLine: LineUpdate?) async throws -> String {
        let (bytes, response) = try await Self.transport.bytes(for: request)
        defer { bytes.task.cancel() }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else {
            if provider == .custom, [400, 415, 422, 501].contains(status), partial != nil || onLine != nil {
                var reason = Data()
                for try await byte in bytes.prefix(2048) { reason.append(byte) }
                if String(decoding: reason, as: UTF8.self).localizedCaseInsensitiveContains("stream") {
                    throw Unsupported.streaming
                }
            }
            if status == 408 || status == 504 {
                if provider == .index { throw GatewayTimeout.noResponse }
                throw URLError(.timedOut)
            }
            if status == 502 || status == 503 { throw Problem.serverBusy }
            throw Problem.message("请求失败，HTTP \(status)")
        }
        var result = TranslationStream()
        var lastUpdate: ContinuousClock.Instant?
        for try await line in bytes.lines {
            try Task.checkCancellation()
            let event = try result.read(line)
            if event == .done { break }
            if event == .line, let onLine { await onLine(result.text) }
            if let partial, event != .none, !result.text.isEmpty,
               lastUpdate.map({ $0.duration(to: .now) >= .milliseconds(75) }) ?? true {
                lastUpdate = .now
                await partial(result.text)
            }
        }
        return try result.finish()
    }

    func translate(_ lines: [String], target: String, image: Data? = nil,
                   progress: TranslationPlan.Progress? = nil, partial: Partial? = nil) async throws -> [String] {
        guard !lines.isEmpty else { return [] }
        guard lines.count > 1, partial == nil else {
            return try await translateBatch(lines, target: target, image: image, partial: partial)
        }
        if image != nil {
            // Keep image + numbered text together. Never upload one picture per batch.
            let update: LineUpdate = { stream in
                guard let rows = TranslationPlan.completed(stream, count: lines.count, base: 0) else { return }
                let done = rows.compactMap { $0 }.count
                await progress?(zip(rows, lines).map { $0 ?? $1 }, done, rows.count)
            }
            return try await translateBatch(lines, target: target, image: image, partial: nil,
                                            onLine: progress == nil ? nil : update)
        }
        let base = provider == .index ? 1 : 0
        return try await TranslationPlan(lines, prioritizeFirstRows: progress != nil).translate(progress: progress) { group, receive in
            let update: LineUpdate = { stream in
                if let rows = TranslationPlan.completed(stream, count: group.count, base: base) { await receive?(rows) }
            }
            return try await self.translateBatch(group, target: target, image: nil, partial: nil,
                                                 onLine: receive == nil || group.count == 1 ? nil : update)
        }
    }

    private func translateBatch(_ lines: [String], target: String, image: Data?, partial: Partial?, onLine: LineUpdate? = nil) async throws -> [String] {
        let language = provider == .index && target == "中文" ? "简体中文" : target
        let base = provider == .index ? 1 : 0
        let text = lines.enumerated().map {
            "[\($0.offset + base)] " + $0.element.replacingOccurrences(of: "\n", with: " ")
        }.joined(separator: "\n")
        let prompt: String
        if provider == .index {
            prompt = lines.count == 1
                ? "请将以下文本翻译为\(language)，直接输出翻译结果，不要进行任何解释。\n\n" + lines[0]
                : "请将以下文本逐行翻译为\(language)，每行开头的 [编号] 原样保留，行数不变，直接输出翻译结果，不要进行任何解释。\n\n" + text
        } else {
            prompt = lines.count == 1
                ? "请翻译为\(target)，只返回译文。\n" + lines[0]
                : "逐行翻译为\(target)，每行保留开头的 [编号]、正文中的数字（包括 0）和专有标识，不要合并行，只返回译文。\n" + text
        }
        let key = provider == .index && image == nil && prompt.utf8.count <= 16_384
            ? SHA256.hash(data: Data(prompt.utf8)) : nil
        if let key, let cached = await RecentTranslations.shared.lookup(key), cached.count == lines.count {
            try Task.checkCancellation()
            return cached
        }
        let reply: String
        do { reply = try await chat(prompt, image: image, partial: partial, onLine: onLine) } catch {
            guard image != nil, !Task.isCancelled else { throw error }
            reply = try await chat(prompt, image: nil, partial: partial, onLine: onLine)
        }
        if lines.count == 1 {
            if let key { await RecentTranslations.shared.store([reply], for: key) }
            return [reply]
        }
        let pieces = TranslationPlan.numbered(reply, count: lines.count, base: base)
        var output = [String]()
        // Bound recovery work if the service returns an unnumbered paragraph.
        var retries = 0
        for i in lines.indices {
            try Task.checkCancellation()
            if let value = pieces[i], !value.isEmpty {
                output.append(value)
            } else if provider == .index, retries < 4 {
                retries += 1
                // Never shift later captions into a missing slot.
                let single = "请将以下文本翻译为\(language)，直接输出翻译结果，不要进行任何解释。\n\n" + lines[i]
                output.append(try await chat(single, image: nil))
            } else {
                throw Problem.message("译文分段不完整，请重试")
            }
        }
        if let key { await RecentTranslations.shared.store(output, for: key) }
        return output
    }

    func recognize(_ image: Data) async throws -> [[String]] {
        let reply = try await chat("识别图片中的文字，按行和列输出二维 JSON 字符串数组，普通文本每行一列。保留空单元格和前导零。仅返回 JSON。", image: image)
        guard let start = reply.firstIndex(of: "["), let end = reply.lastIndex(of: "]"), start < end else {
            throw Problem.message("表格格式错误")
        }
        let rows = try JSONDecoder().decode([[String]].self, from: Data(reply[start...end].utf8))
        guard let first = rows.first, !first.isEmpty, rows.allSatisfy({ $0.count == first.count }) else {
            throw Problem.message("表格不完整")
        }
        return rows
    }
}

struct TranslationSettings: View {
    @State var config = TranslationService.current
    @State var key = ""
    @State var status = ""
    @State var models: [String] = []
    @State private var connecting = false
    @State private var failed = false
    @State private var confirmDelete = false

    var body: some View {
        Form {
            Section {
                Picker("翻译服务", selection: $config.provider) {
                    ForEach(TranslationService.Provider.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.onChange(of: config.provider) {
                    status = ""
                    key = ""
                }
            } footer: {
                Text(config.provider == .apple
                     ? "需 macOS 15 或更高版本。首次使用可能要下载语言包。"
                     : config.provider == .index
                     ? "仅将待译文字发送至哔哩哔哩。"
                     : config.sendsImage
                     ? "识别与翻译会发送图片。打码仅在本机完成。"
                     : "仅发送待译文字。")
            }
            if config.provider == .custom {
                Section("接口配置") {
                    HStack {
                        TextField("接口地址", text: $config.base, prompt: Text("https://…/v1")).onChange(of: config.base) {
                            key = ""
                            models = []
                            config.vision = false
                            status = ""
                        }
                        Menu("预设") {
                            ForEach(TranslationService.endpoints, id: \.1) { name, url in
                                Button(name) {
                                    guard config.base != url else { return }
                                    config.base = url
                                    config.model = ""
                                    config.thinking = false
                                }
                            }
                        }.fixedSize()
                    }
                    SecureField("API 密钥", text: $key, prompt: Text("留空沿用已保存的密钥"))
                    HStack {
                        TextField("模型名称", text: $config.model)
                        if !models.isEmpty {
                            Menu("选择") {
                                ForEach(models, id: \.self) { item in Button(item) { config.model = item } }
                            }.fixedSize()
                        }
                        Button("获取模型") {
                            run {
                                models = try await config.models()
                                return "找到 \(models.count) 个模型"
                            }
                        }
                    }
                    Button("删除密钥…", role: .destructive) { confirmDelete = true }
                        .confirmationDialog("删除此地址的密钥并保存设置？", isPresented: $confirmDelete, titleVisibility: .visible) {
                            Button("删除密钥", role: .destructive) { save(remove: true) }
                            Button("取消", role: .cancel) {}
                        }
                }
                Section("模型选项") {
                    Toggle("思考模式", isOn: $config.thinking)
                    Toggle("AI 识图", isOn: $config.vision)
                }
            }
        }
        .frame(height: config.provider == .custom ? 464 : 105)
        .disabled(connecting)
        // Keep connection feedback and actions visible when the form scrolls.
        .padding(.bottom, 48)
        .overlay(alignment: .bottom) {
            HStack(spacing: 10) {
                if connecting { ProgressView().controlSize(.small) }
                Text(status).font(.callout)
                    .foregroundStyle(failed ? Color.red : Color.secondary)
                    .lineLimit(2).help(status)
                Spacer()
                if config.provider != .apple {
                    Button("测试连接") { run { try await config.translate(["Hello"], target: "中文").joined() } }
                }
                Button("保存") { save(remove: false) }.buttonStyle(.borderedProminent)
            }.disabled(connecting).padding(.horizontal, 20).padding(.bottom, 16)
        }
    }

    private func save(remove: Bool) {
        do {
            try config.save(secret: remove ? "" : key, remove: remove)
            key = ""
            failed = false
            status = remove ? "已删除密钥并保存设置" : "已保存"
        } catch {
            failed = true
            status = error.localizedDescription
        }
    }

    private func run(_ work: @escaping @MainActor () async throws -> String) {
        guard key.isEmpty else {
            failed = true
            status = "请先保存密钥"
            return
        }
        failed = false
        connecting = true
        status = "正在连接…"
        Task {
            defer { connecting = false }
            do { status = try await work() }
            catch {
                failed = true
                status = error.localizedDescription
            }
        }
    }
}
