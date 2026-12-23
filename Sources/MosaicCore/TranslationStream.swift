import Foundation

/// OpenAI-compatible servers may ignore stream=true and send one JSON object.
/// Accept both without resending the user's request. URLSession.AsyncBytes.lines
/// has already joined TCP fragments (including split UTF-8 scalars) here.
public struct TranslationStream {
    public enum Failure: LocalizedError {
        case invalid, incomplete
        public var errorDescription: String? {
            self == .incomplete ? "译文不完整，请重试" : "翻译服务未返回有效译文"
        }
    }
    public enum Event: Equatable { case none, content, line, done }
    private var json = ""
    private var streaming = false
    private var stopped = false
    private var size = 0
    private var prefix = ""
    private var inAnswer = false
    public private(set) var text = ""

    public init() {}

    public mutating func read(_ line: String) throws -> Event {
        size += line.utf8.count
        guard size <= 16 * 1024 * 1024 else { throw Failure.invalid }
        if line.isEmpty || line.hasPrefix(":") || line.hasPrefix("event:") ||
            line.hasPrefix("id:") || line.hasPrefix("retry:") { return .none }
        guard line.hasPrefix("data:") else {
            guard !streaming else { throw Failure.invalid }
            json += line + "\n"
            return .none
        }
        guard json.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure.invalid }
        streaming = true
        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
        if payload == "[DONE]" { stopped = true; return .done }
        guard !payload.isEmpty else { return .none }
        return try append(payload)
    }

    public mutating func finish() throws -> String {
        if !streaming { _ = try append(json) }
        guard stopped else { throw Failure.incomplete }
        let result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.isEmpty else { throw Failure.invalid }
        return result
    }

    private mutating func append(_ payload: String) throws -> Event {
        guard let reply = try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
              reply["error"] == nil, let choices = reply["choices"] as? [[String: Any]] else { throw Failure.invalid }
        guard let choice = choices.first else { return .none } // Usage trailer.
        if let end = choice["finish_reason"] as? String {
            guard end == "stop" else { throw Failure.incomplete }
            stopped = true
        }
        let message = choice["message"] as? [String: Any]
        if message != nil { stopped = true }
        let delta = choice["delta"] as? [String: Any]
        guard var content = (message ?? delta)?["content"] as? String, !content.isEmpty else { return .none }
        // Only display the answer. Some local models embed a leading thinking
        // block in content, even splitting its opening and closing tags.
        if !inAnswer {
            prefix += content
            let start = prefix.drop(while: \.isWhitespace)
            if "<think>".hasPrefix(start) { return .none }
            if start.hasPrefix("<think>") {
                guard let end = content.contains(">") ? prefix.range(of: "</think>") : nil else { return .none }
                content = String(prefix[end.upperBound...])
            } else {
                content = prefix
            }
            prefix = ""
            inAnswer = true
        }
        text += content
        return content.contains(where: \.isNewline) ? .line : .content
    }
}
