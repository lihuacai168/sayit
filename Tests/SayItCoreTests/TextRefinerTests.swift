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
        XCTAssertTrue(sys.contains("4B"))
        XCTAssertTrue(sys.contains("阿拉伯数字"))

        let user = TextRefinerPrompt.userPrompt(rawTranscript: "嗯测试一下")
        XCTAssertEqual(user, "<transcript>\n嗯测试一下\n</transcript>")
    }

    func testNormalizeNumericUnitsConvertsChineseNumeralsWithTechUnits() {
        XCTAssertEqual(
            TextRefinerGuardrail.normalizeNumericUnits("这个四B的模型效果不错，比零点六B和一点七B强很多。"),
            "这个4B的模型效果不错，比0.6B和1.7B强很多。"
        )
        XCTAssertEqual(
            TextRefinerGuardrail.normalizeNumericUnits("四 B 是一个纯阿拉伯数字加英文的。"),
            "4B 是一个纯阿拉伯数字加英文的。"
        )
        XCTAssertEqual(
            TextRefinerGuardrail.normalizeNumericUnits("十六GB内存，四-bit量化占二点三GB，大概四百MB，响应三百ms。"),
            "16GB内存，4-bit量化占2.3GB，大概400MB，响应300ms。"
        )
        XCTAssertEqual(
            TextRefinerGuardrail.normalizeNumericUnits("四K分辨率，一百二十Hz刷新率，两T硬盘，五G网络，一点五x倍速。"),
            "4K分辨率，120Hz刷新率，2T硬盘，5G网络，1.5x倍速。"
        )
        XCTAssertEqual(
            TextRefinerGuardrail.normalizeNumericUnits("四零五B、七十二B、五百十二MB、二五六GB、一千零二十四KB、一百二FPS"),
            "405B、72B、512MB、256GB、1024KB、120FPS"
        )
        XCTAssertEqual(
            TextRefinerGuardrail.normalizeNumericUnits("Qwen3四B模型"),
            "Qwen3 4B模型"
        )
        // Space-split units occasionally emitted by 4-bit ASR (e.g. "十六 G B" -> "16GB")
        XCTAssertEqual(
            TextRefinerGuardrail.normalizeNumericUnits("在十六 G B 内存上占二点三 G B，响应三百 m s。"),
            "在16GB 内存上占2.3GB，响应300ms。"
        )
        // Applied automatically during sanitize()
        XCTAssertEqual(
            TextRefinerGuardrail.sanitize("<think>ok</think>我觉得四B够用了。"),
            "我觉得4B够用了。"
        )
    }

    func testNormalizeNumericUnitsPreservesIdiomsApproximationsAndCompoundWords() {
        let unchanged = [
            "多占一点内存，大概两三个核心功能。",
            "还有一点Bug需要修。",
            "唯一B站视频、统一B端接口、万一B方案失败。",
            "周一B组开会，高三B班，第一B方案。",
            "内存大概两三GB，或者三四B，几十GB，几百MB，上百GB，一两百MB，两三百MB。",
            "写一个API，三心二意，十全十美。",
        ]
        for sample in unchanged {
            XCTAssertEqual(TextRefinerGuardrail.normalizeNumericUnits(sample), sample)
        }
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

        store1.update {
            $0.refinerPreset = .medium17B
            $0.modelPreset = .large17B4Bit
        }
        let store2 = SettingsStore(defaults: suite)
        XCTAssertEqual(store2.current.refinerPreset, .medium17B)
        XCTAssertEqual(store2.current.modelPreset, .large17B4Bit)
    }

    func testSettingsStoreMigratesLegacyQwen34BRefinerPreset() {
        let suiteName = "sayit.refiner.migration.\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: suiteName)!
        suite.set("mlx-community/Qwen3-4B-4bit", forKey: "sayit.refinerPreset")

        let migratedStore = SettingsStore(defaults: suite)
        XCTAssertEqual(migratedStore.current.refinerPreset, .large4B)
        XCTAssertEqual(migratedStore.current.refinerPreset.rawValue, "mlx-community/Qwen3-4B-Instruct-2507-4bit")
    }
}
