import Foundation

/// Built-in Text Refiner model presets backed by in-process MLXLLM (4-bit Qwen3).
public enum RefinerModelPreset: String, CaseIterable, Sendable, Equatable, Identifiable {
    case off = "off"
    case small06B = "mlx-community/Qwen3-0.6B-4bit"
    case medium17B = "mlx-community/Qwen3-1.7B-4bit"
    case large4B = "mlx-community/Qwen3-4B-Instruct-2507-4bit"

    /// Resolves a persisted raw value, seamlessly migrating legacy preset IDs.
    public static func fromStoredRawValue(_ rawValue: String) -> RefinerModelPreset {
        if let exact = RefinerModelPreset(rawValue: rawValue) {
            return exact
        }
        if rawValue == "mlx-community/Qwen3-4B-4bit" {
            return .large4B
        }
        return .off
    }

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
        4. 合理断句并补全标点（逗号、句号、问号、冒号），规范中英文混排。
        5. 数字规范：与英文、单位、型号、版本号搭配的数字（如 4B、1.7B、16GB、macOS 15、Python 3.12）以及明确的时间、数值、时长、百分比（如 10点、5秒、50%），一律使用阿拉伯数字，不要把阿拉伯数字改写成汉字；成语、固定搭配、约数和序数词保留汉字（如一点、两三个、第一、一般）。
        """

        let trimmed = hotwords
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .prefix(maxHotwords)

        if !trimmed.isEmpty {
            prompt += "\n6. 专有名词表（遇同音词优先纠正为以下拼写）：" + trimmed.joined(separator: ", ")
        }

        prompt += """

        示例：
        输入：<transcript>嗯那个明天不对后天上午十点开会吧</transcript>
        输出：后天上午10点开会吧。
        输入：<transcript>就是说我们用派森写了个脚本啊然后测试了一下速度还行</transcript>
        输出：我们用 Python 写了个脚本，测试了一下，速度还行。
        输入：<transcript>嗯这个四B的模型在十六GB内存上跑macOS十五大概占二点三GB</transcript>
        输出：这个 4B 的模型在 16GB 内存上跑 macOS 15 大概占 2.3GB。
        输入：<transcript>嗯帮我看看明天上海天气怎么样</transcript>
        输出：帮我看看明天上海天气怎么样？
        输入：<transcript>um I think we should like test it first</transcript>
        输出：I think we should test it first.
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

        text = normalizeNumericUnits(text)

        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Deterministic Chinese-Numeral + Technical-Unit Normalizer

    private static let multiCharUnitsPattern =
        "GiB|MiB|KiB|TiB|G B|M B|K B|T B|P B|H z|m s|GB|MB|KB|TB|PB|gb|mb|kb|tb|GHz|MHz|kHz|KHz|Hz|Gbps|Mbps|Kbps|kbps|bps|FPS|fps|bits|bit|Bits|Bit|Bytes|Byte|bytes|byte|mAh|kWh|Wh|ms|ns|us|μs|px|pt|dp|sp|rem|em|dB|nm|mm|cm|km|kg|mg|mL|ml"

    private static let singleCharUnitsPattern = "[BbKMGTWVxXD]"

    private static let numericUnitRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "([零〇一二两三四五六七八九十百千点]+)(?:( )|-)?(\(multiCharUnitsPattern)|\(singleCharUnitsPattern))(?![A-Za-z])",
        options: []
    )

    /// Characters that form approximate quantifiers when immediately preceding a Chinese numeral (e.g. "几十GB", "数十MB").
    private static let approximatePrefixChars: Set<Character> = ["几", "数"]

    /// Characters that form non-numeric Chinese words ending in a numeral when preceding a single-letter suffix
    /// (e.g. "唯一B站", "统一B端", "万一B方案", "周一B组", "高三B班", "第一B").
    private static let singleLetterCompoundPrefixes: Set<Character> = [
        "唯", "统", "之", "专", "单", "不", "万", "第",
        "初", "周", "期", "拜", "大", "高", "研", "老", "小", "双", "阿",
    ]

    /// Converts unambiguous hybrid Chinese-numeral + Latin technical-unit tokens (e.g. "四B" -> "4B",
    /// "一点七B" -> "1.7B", "十六GB" -> "16GB", "四-bit" -> "4-bit") to Arabic numerals while leaving
    /// ordinary Chinese prose, idioms, approximations ("两三GB", "几十GB"), and compound words ("唯一B站") intact.
    public static func normalizeNumericUnits(_ text: String) -> String {
        guard let regex = numericUnitRegex else { return text }
        let fullRange = NSRange(text.startIndex..., in: text)
        let matches = regex.matches(in: text, options: [], range: fullRange)
        guard !matches.isEmpty else { return text }

        var result = text
        for match in matches.reversed() {
            guard let fullMatchRange = Range(match.range, in: result),
                  let numRange = Range(match.range(at: 1), in: result),
                  let unitRange = Range(match.range(at: 3), in: result)
            else { continue }

            let numToken = String(result[numRange])
            let unitToken = String(result[unitRange])
            let hasHyphen = match.range(at: 2).location == NSNotFound
                && result[numRange.upperBound..<unitRange.lowerBound] == "-"

            // Only preserve hyphen for bit/bits (e.g. "四-bit" -> "4-bit"); reject hyphen for other units
            if hasHyphen && !["bit", "bits", "Bit", "Bits"].contains(unitToken) {
                continue
            }

            let prevChar: Character? = fullMatchRange.lowerBound > result.startIndex
                ? result[result.index(before: fullMatchRange.lowerBound)]
                : nil

            if let prev = prevChar {
                if approximatePrefixChars.contains(prev) {
                    continue
                }
                if unitToken.count == 1 && !numToken.contains("点") && singleLetterCompoundPrefixes.contains(prev) {
                    continue
                }
            }

            guard let arabic = parseChineseNumber(numToken) else { continue }

            let leadingSeparator: String
            if let prev = prevChar, prev.isASCII, prev.isNumber {
                leadingSeparator = " "
            } else {
                leadingSeparator = ""
            }
            let middleSeparator = hasHyphen ? "-" : ""
            let normalizedUnit = unitToken.replacingOccurrences(of: " ", with: "")
            result.replaceSubrange(fullMatchRange, with: leadingSeparator + arabic + middleSeparator + normalizedUnit)
        }
        return result
    }

    private static let chineseDigitMap: [Character: Int] = [
        "零": 0, "〇": 0, "一": 1, "二": 2, "两": 2,
        "三": 3, "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9,
    ]

    /// Parses a Chinese numeral (integer, decimal, or 3+ digit-by-digit sequence like "四零五"/"二五六")
    /// into its Arabic numeral string, returning `nil` for ambiguous or malformed forms (e.g. "一点", "两三", "一两百", "百").
    static func parseChineseNumber(_ token: String) -> String? {
        guard !token.isEmpty else { return nil }

        let parts = token.split(separator: "点", omittingEmptySubsequences: false)
        if parts.count == 2 {
            let intPart = String(parts[0])
            let fracPart = String(parts[1])
            guard !intPart.isEmpty, !fracPart.isEmpty else { return nil }
            guard let intArabic = parseChineseInteger(intPart) else { return nil }

            var fracArabic = ""
            fracArabic.reserveCapacity(fracPart.count)
            for ch in fracPart {
                guard ch != "两", let d = chineseDigitMap[ch] else { return nil }
                fracArabic.append(String(d))
            }
            return "\(intArabic).\(fracArabic)"
        } else if parts.count == 1 {
            return parseChineseInteger(token)
        } else {
            return nil
        }
    }

    private static func parseChineseInteger(_ token: String) -> String? {
        guard !token.isEmpty else { return nil }

        let hasPlaceUnit = token.contains { $0 == "十" || $0 == "百" || $0 == "千" }
        if !hasPlaceUnit {
            if token.count == 1 {
                guard let ch = token.first, let d = chineseDigitMap[ch] else { return nil }
                return String(d)
            }
            // Reject 2-digit sequences without place units to avoid mangling approximations like "两三"/"三四"
            guard token.count >= 3 else { return nil }
            var digits = ""
            digits.reserveCapacity(token.count)
            for ch in token {
                guard ch != "两", let d = chineseDigitMap[ch] else { return nil }
                digits.append(String(d))
            }
            return digits
        }

        var total = 0
        var currentDigit: Int? = nil
        var currentWasLiang = false
        var lastUnit = 10000
        var sawZero = false

        for ch in token {
            if ch == "零" || ch == "〇" {
                guard currentDigit == nil, total > 0, !sawZero else { return nil }
                sawZero = true
            } else if let d = chineseDigitMap[ch] {
                guard currentDigit == nil else { return nil }
                currentDigit = d
                currentWasLiang = (ch == "两")
            } else if ch == "千" || ch == "百" || ch == "十" {
                let unit: Int = (ch == "千") ? 1000 : (ch == "百" ? 100 : 10)
                guard unit < lastUnit else { return nil }

                let multiplier: Int
                if let d = currentDigit {
                    if unit == 10 && currentWasLiang { return nil }
                    multiplier = d
                } else {
                    // Bare "十" is valid at start ("十", "十六") or right after "百" without zero ("五百十二")
                    guard unit == 10 && (total == 0 || (lastUnit == 100 && !sawZero)) else { return nil }
                    multiplier = 1
                }

                total += multiplier * unit
                currentDigit = nil
                currentWasLiang = false
                lastUnit = unit
                sawZero = false
            } else {
                return nil
            }
        }

        if let d = currentDigit {
            if !sawZero && lastUnit >= 100 {
                // Colloquial trailing unit: "一百二" -> 120, "一千五" -> 1500
                total += d * (lastUnit / 10)
            } else {
                total += d
            }
        } else if sawZero {
            return nil
        }

        return total > 0 ? String(total) : nil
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
