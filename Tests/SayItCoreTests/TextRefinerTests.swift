import XCTest
@testable import SayItCore

private struct StubRefiner: TextRefiner {
    let behavior: @Sendable (RefineRequest) async throws -> String

    func refine(_ request: RefineRequest) async throws -> String {
        try await behavior(request)
    }
}

final class TextRefinerTests: XCTestCase {
    func testSanitizeStripsThinkBlocksAndTranscriptTags() {
        let output = """
        <think>
        用户说了一些语气词，我要去掉嗯和那个。
        </think>
        <transcript>
        明天下午三点开会。
        </transcript>
        """
        XCTAssertEqual(TextRefinerGuardrail.sanitize(output), "明天下午三点开会。")
    }

    func testSanitizeStripsUnclosedThinkTag() {
        let output = "后天见。<think>还没思考完"
        XCTAssertEqual(TextRefinerGuardrail.sanitize(output), "后天见。")
    }

    func testValidateRejectsEmptyAndHallucinatedExpansion() {
        XCTAssertNil(TextRefinerGuardrail.validate(candidate: "   \n ", rawTranscript: "明天天气怎么样"))

        let raw = "明天北京天气怎么样"
        let answered = "明天北京天气晴朗，最高气温25度，最低气温14度，微风，非常适合外出游玩，建议穿薄外套。"
        XCTAssertNil(TextRefinerGuardrail.validate(candidate: answered, rawTranscript: raw))

        let cleaned = "明天北京天气怎么样？"
        XCTAssertEqual(TextRefinerGuardrail.validate(candidate: cleaned, rawTranscript: raw), cleaned)

        let longRaw = "就是说我们这个项目目前大概还有两三个核心功能没有做完然后明天上午开个会"
        XCTAssertNil(TextRefinerGuardrail.validate(candidate: "明天上午开个会。", rawTranscript: longRaw))
    }

    func testPromptIncludesHotwordsUpToLimit() {
        let hotwords = (1...120).map { "Term\($0)" }
        let sys = TextRefinerPrompt.systemPrompt(hotwords: hotwords)
        XCTAssertTrue(sys.contains("Term1"))
        XCTAssertTrue(sys.contains("Term100"))
        XCTAssertFalse(sys.contains("Term101"))

        let user = TextRefinerPrompt.userPrompt(rawTranscript: "嗯测试一下")
        XCTAssertEqual(user, "<transcript>\n嗯测试一下\n</transcript>")
    }

    func testRunWithFallbackHandlesSuccessErrorTimeoutAndGuardrail() async {
        // 1. Success
        let okRefiner = StubRefiner { _ in "<think>ok</think>今天下午三点开会。" }
        let ok = await TextRefinerGuardrail.runWithFallback(
            rawTranscript: "嗯那个今天下午三点开会",
            language: "zh",
            hotwords: ["Swift"],
            refiner: okRefiner
        )
        XCTAssertEqual(ok, RefineOutcome(text: "今天下午三点开会。", wasRefined: true, fallbackReason: nil))

        // 2. Error fallback
        struct DummyError: Error {}
        let errRefiner = StubRefiner { _ in throw DummyError() }
        let err = await TextRefinerGuardrail.runWithFallback(
            rawTranscript: "原始转写",
            language: nil,
            hotwords: [],
            refiner: errRefiner
        )
        XCTAssertEqual(err.text, "原始转写")
        XCTAssertFalse(err.wasRefined)
        XCTAssertNotNil(err.fallbackReason)

        // 3. Timeout fallback
        let slowRefiner = StubRefiner { _ in
            try await Task.sleep(for: .seconds(2))
            return "太慢了"
        }
        let timedOut = await TextRefinerGuardrail.runWithFallback(
            rawTranscript: "原始转写",
            language: nil,
            hotwords: [],
            refiner: slowRefiner,
            timeoutSecs: 0.05
        )
        XCTAssertEqual(timedOut, RefineOutcome(text: "原始转写", wasRefined: false, fallbackReason: "timeout"))

        // 4. Hallucination length guardrail fallback
        let verboseRefiner = StubRefiner { _ in
            "好的！明天北京天气非常好，晴空万里，温度适宜，建议您早上带一件轻便的外套出门哦！"
        }
        let guarded = await TextRefinerGuardrail.runWithFallback(
            rawTranscript: "明天北京天气怎么样",
            language: "zh",
            hotwords: [],
            refiner: verboseRefiner
        )
        XCTAssertEqual(guarded, RefineOutcome(text: "明天北京天气怎么样", wasRefined: false, fallbackReason: "guardrail"))
    }

    func testSettingsStoreDefaultsAndPersistsRefinerPreset() {
        let suiteName = "sayit.refiner.settings.\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: suiteName)!
        let store1 = SettingsStore(defaults: suite)
        XCTAssertEqual(store1.current.refinerPreset, .off)

        store1.update { $0.refinerPreset = .medium17B }
        let store2 = SettingsStore(defaults: suite)
        XCTAssertEqual(store2.current.refinerPreset, .medium17B)
    }
}
