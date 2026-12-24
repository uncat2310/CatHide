import Foundation

/// A page may contain hundreds of captions. Batches have independent line
/// numbers and are always restored to their original positions, even when
/// the second request finishes before the first one.
public struct TranslationPlan: Sendable {
    private let source: [String]
    private let positions: [[Int]]
    public let batches: [[String]]

    public init(_ source: [String], prioritizeFirstRows: Bool = false, keepNumbersLocal: Bool = false) {
        self.source = source
        var lookup: [String: Int] = [:]
        var positions: [[Int]] = []
        var unique: [String] = []
        for (index, text) in source.enumerated() {
            if keepNumbersLocal && !text.contains(where: \.isLetter) { continue }
            if source.count > 8 {
                // A spinner, caret or checkbox often reads as a single Latin
                // letter. Translating it would paint over the actual icon.
                if text.utf8.count == 1 || text.hasPrefix("https://") || text.hasPrefix("http://") { continue }
                if let other = lookup[text] {
                    positions[other].append(index)
                    continue
                }
                if text.count <= 48 { lookup[text] = positions.count }
            }
            unique.append(text)
            positions.append([index])
        }
        self.positions = positions

        // The two streams can show completed rows immediately. A separate
        // five-label request used to put the rest of the page back in the queue.
        if prioritizeFirstRows, let split = Self.parallelSplit(unique) {
            self.batches = [Array(unique[..<split]), Array(unique[split...])]
            return
        }
        var batches: [[String]] = []
        var group: [String] = []
        var length = 0
        for text in unique {
            if !group.isEmpty && (group.count >= 22 || length + text.count > 1150) {
                batches.append(group)
                group = []
                length = 0
            }
            group.append(text)
            length += text.count
        }
        if !group.isEmpty { batches.append(group) }
        self.batches = batches
    }

    /// Balance numbered captions by text length, including the per-row
    /// numbering overhead. Keep short menus together and long pages bounded.
    private static func parallelSplit(_ lines: [String]) -> Int? {
        guard (11...80).contains(lines.count) else { return nil }
        let lengths = lines.map(\.count)
        let total = lengths.reduce(0, +)
        guard total <= 2300 else { return nil }
        var first = 0, best = Int.max
        var split: Int?
        for i in 1..<lines.count {
            first += lengths[i - 1]
            guard max(i, lines.count - i) <= 40, max(first, total - first) <= 1150 else { continue }
            let delta = abs(2 * (first + 6 * i) - (total + 6 * lines.count))
            if delta < best { best = delta; split = i }
        }
        return split
    }

    public typealias Progress = @Sendable ([String], Int, Int) async -> Void

    public typealias Fragments = @Sendable ([String?]) async -> Void

    private actor Page {
        let positions: [[Int]]
        let progress: Progress?
        var text: [String]
        var ready = Set<Int>()

        init(_ plan: TranslationPlan, progress: Progress?) {
            self.positions = plan.positions
            self.text = plan.source
            self.progress = progress
        }

        func receive(_ lines: [String?], at offset: Int) async {
            guard !Task.isCancelled else { return }
            let previous = ready.count
            for (i, value) in lines.enumerated() {
                guard let value, !value.isEmpty, positions.indices.contains(offset + i) else { continue }
                ready.insert(offset + i)
                for j in positions[offset + i] { text[j] = value }
            }
            if ready.count > previous, ready.count < positions.count {
                await progress?(text, ready.count, positions.count)
            }
        }
    }

    public func translate(progress: Progress? = nil,
                          using send: @escaping @Sendable ([String], Fragments?) async throws -> [String]) async throws -> [String] {
        let page = Page(self, progress: progress)
        var offset = 0
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (i, input) in batches.enumerated() {
                if i >= 2 { try await group.next() }
                try Task.checkCancellation()
                group.addTask { [offset] in
                    let receive: Fragments = { lines in
                        guard lines.count == input.count else { return }
                        await page.receive(lines, at: offset)
                    }
                    let answer = try await send(input, progress == nil ? nil : receive)
                    guard answer.count == input.count else { throw CocoaError(.fileReadCorruptFile) }
                    await page.receive(answer, at: offset)
                }
                offset += input.count
            }
            try await group.waitForAll()
        }
        try Task.checkCancellation()
        return await page.text
    }

    /// Only complete, numbered lines can be displayed before the final response.
    /// A transport chunk may end halfway through a number or a translated word.
    public static func completed(_ stream: String, count: Int, base: Int = 1) -> [String?]? {
        guard let end = stream.lastIndex(where: \.isNewline) else { return nil }
        return numbered(String(stream[..<end]), count: count, base: base)
    }

    /// Keep the response numbering intact. Treat repeated IDs as missing
    /// instead of shifting everything after them by one line.
    public static func numbered(_ reply: String, count: Int, base: Int) -> [String?] {
        guard count > 0 else { return [] }
        var output = [String?](repeating: nil, count: count)
        var duplicates = Set<Int>()
        var last: Int?
        for raw in reply.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard let first = line.first else { continue }
            if "[【［".contains(first), let end = line.firstIndex(where: { "]】］".contains($0) }),
               let n = Int(line[line.index(after: line.startIndex)..<end]) {
                guard n >= base, n - base < count else { last = nil; continue }
                let index = n - base
                guard output[index] == nil, !duplicates.contains(index) else {
                    duplicates.insert(index)
                    output[index] = nil
                    last = nil
                    continue
                }
                output[index] = line[line.index(after: end)...].trimmingCharacters(in: .whitespaces)
                last = index
            } else if let i = last, let value = output[i] {
                output[i] = value.isEmpty ? line : value + " " + line
            }
        }
        return output
    }
}
