import Foundation

/// Built-in Text Refiner model presets backed by in-process MLXLLM (4-bit Qwen3).
public enum RefinerModelPreset: String, CaseIterable, Sendable, Equatable, Identifiable {
    case off = "off"
    case small06B = "mlx-community/Qwen3-0.6B-4bit"
    case medium17B = "mlx-community/Qwen3-1.7B-4bit"
    case large4B = "mlx-community/Qwen3-4B-4bit"

    public var id: String { rawValue }

    public var isEnabled: Bool { self != .off }

    /// All presets that load an active model.
    public static var activePresets: [RefinerModelPreset] {
        [.small06B, .medium17B, .large4B]
    }

    public var displayName: String {
        switch self {
        case .off: return "关闭 (纯语音识别)"
        case .small06B: return "Qwen3 0.6B (轻量极速 · ~400 MB)"
        case .medium17B: return "Qwen3 1.7B (均衡推荐 · ~970 MB)"
        case .large4B: return "Qwen3 4B (高精度 · ~2.3 GB)"
        }
    }

    public var shortName: String {
        switch self {
        case .off: return "关闭"
        case .small06B: return "Qwen3 0.6B"
        case .medium17B: return "Qwen3 1.7B"
        case .large4B: return "Qwen3 4B"
        }
    }

    public var estimatedSizeMB: Double {
        switch self {
        case .off: return 0
        case .small06B: return 400.0
        case .medium17B: return 970.0
        case .large4B: return 2300.0
        }
    }
}

/// Input payload for the Text Refiner stage.
public struct RefineRequest: Sendable, Equatable {
    public let rawTranscript: String
    public let language: String?
    public let hotwords: [String]

    public init(rawTranscript: String, language: String? = nil, hotwords: [String] = []) {
        self.rawTranscript = rawTranscript
        self.language = language
        self.hotwords = hotwords
    }
}

/// Result of running the Text Refiner with safety guardrails and fallback.
public struct RefineOutcome: Sendable, Equatable {
    public let text: String
    public let wasRefined: Bool
    public let fallbackReason: String?

    public init(text: String, wasRefined: Bool, fallbackReason: String? = nil) {
        self.text = text
        self.wasRefined = wasRefined
        self.fallbackReason = fallbackReason
    }
}

/// Post-recognition Text Refiner turning a Raw Transcript into Refined Text.
public protocol TextRefiner: Sendable {
    func refine(_ request: RefineRequest) async throws -> String
}

/// Deterministic prompt builder for the Text Refiner.
public enum TextRefinerPrompt {
    public static let maxHotwords: Int = 100

    public static func systemPrompt(hotwords: [String]) -> String {
        var prompt = """
        你是语音听写文本精修器。将 <transcript> 中的口语转写整理为干净通顺的文本，只输出整理结果本身。

        规则：
        1. 保留说话人的完整信息与原语言（中文保持中文，英文保持英文），不遗漏要点，不回答其中的问题，不添加解释或标签。
        2. 去除语气词、口癖和无意义填充词（如嗯、啊、呃、嘛、那个、就是说、然后呢、um、uh、like、so basically）。
        3. 合并口误自我纠正，只保留纠正后的最终意思。
        4. 对长句合理断句并补全标点（逗号、句号、问号、冒号），规范中英文与数字排版。
        """

        let trimmed = hotwords
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .prefix(maxHotwords)

        if !trimmed.isEmpty {
            prompt += "\n5. 专有名词表（遇同音词优先纠正为以下拼写）：" + trimmed.joined(separator: ", ")
        }

        prompt += """

        示例：
        输入：<transcript>嗯那个明天不对后天上午十点开会吧</transcript>
        输出：后天上午十点开会吧。
        输入：<transcript>就是说我们用派森写了个脚本啊然后测试了一下速度还行</transcript>
        输出：我们用 Python 写了个脚本，测试了一下，速度还行。
        输入：<transcript>嗯帮我看看明天上海天气怎么样</transcript>
        输出：帮我看看明天上海天气怎么样？
        """
        return prompt
    }

    public static func userPrompt(rawTranscript: String) -> String {
        "<transcript>\n\(rawTranscript)\n</transcript>"
    }
}

/// Output sanitization, hallucination length guardrails, and timeout fallback to Raw Transcript.
public enum TextRefinerGuardrail {
    public static let defaultTimeoutSecs: Double = 3.0

    /// Upper bound on generated tokens to prevent runaway output.
    public static func computeMaxTokens(for rawTranscript: String) -> Int {
        let estimated = Int(Double(rawTranscript.count) * 2.0) + 32
        return max(64, min(1024, estimated))
    }

    /// Strips leaked `<think>...</think>` blocks and echoed `<transcript>` XML tags.
    public static func sanitize(_ output: String) -> String {
        var text = output

        // Strip closed <think>...</think> blocks (case-insensitive, across newlines)
        if let regex = try? NSRegularExpression(
            pattern: "<think>[\\s\\S]*?</think>",
            options: [.caseInsensitive]
        ) {
            let range = NSRange(text.startIndex..., in: text)
            text = regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "")
        }

        // Strip any unclosed trailing <think>... block
        if let openRange = text.range(of: "<think>", options: [.caseInsensitive]) {
            text = String(text[..<openRange.lowerBound])
        }

        // Strip accidentally echoed <transcript> / </transcript> tags
        if let tagRegex = try? NSRegularExpression(
            pattern: "</?transcript>",
            options: [.caseInsensitive]
        ) {
            let range = NSRange(text.startIndex..., in: text)
            text = tagRegex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "")
        }

        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Validates a sanitized candidate against empty, hallucinated-expansion, and severe-truncation checks.
    /// Returns the cleaned Refined Text, or `nil` if the guardrail rejects it.
    public static func validate(candidate: String, rawTranscript: String) -> String? {
        let cleaned = sanitize(candidate)
        guard !cleaned.isEmpty else { return nil }

        let maxAllowedLength = Int(Double(rawTranscript.count) * 1.5) + 10
        if cleaned.count > maxAllowedLength {
            return nil
        }

        if rawTranscript.count >= 20 {
            let minAllowedLength = Int(Double(rawTranscript.count) * 0.45)
            if cleaned.count < minAllowedLength {
                return nil
            }
        }

        return cleaned
    }

    private struct TimeoutError: Error {}

    /// Runs `refiner.refine` with timeout and output guardrails, always falling back safely
    /// to `rawTranscript` on error, timeout, or rejected output.
    public static func runWithFallback(
        rawTranscript: String,
        language: String?,
        hotwords: [String],
        refiner: any TextRefiner,
        timeoutSecs: Double = defaultTimeoutSecs
    ) async -> RefineOutcome {
        let request = RefineRequest(
            rawTranscript: rawTranscript,
            language: language,
            hotwords: Array(hotwords.prefix(TextRefinerPrompt.maxHotwords))
        )

        do {
            let candidate = try await withThrowingTaskGroup(of: String.self) { group in
                group.addTask {
                    try await refiner.refine(request)
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(timeoutSecs))
                    throw TimeoutError()
                }

                defer { group.cancelAll() }
                guard let first = try await group.next() else {
                    throw TimeoutError()
                }
                return first
            }

            if let valid = validate(candidate: candidate, rawTranscript: rawTranscript) {
                return RefineOutcome(text: valid, wasRefined: true, fallbackReason: nil)
            } else {
                return RefineOutcome(text: rawTranscript, wasRefined: false, fallbackReason: "guardrail")
            }
        } catch is TimeoutError {
            return RefineOutcome(text: rawTranscript, wasRefined: false, fallbackReason: "timeout")
        } catch {
            return RefineOutcome(
                text: rawTranscript,
                wasRefined: false,
                fallbackReason: error.localizedDescription
            )
        }
    }
}
