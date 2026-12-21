import Foundation
import MLX
import SayItCore

/// CLI benchmark runner (`SayIt --benchmark-refiner`) that evaluates all active
/// Text Refiner presets through the exact production MLXTextRefiner + Guardrail path.
enum RefinerBenchmark {
    struct CaseItem: Sendable {
        let id: String
        let label: String
        let rawTranscript: String
        let hotwords: [String]
    }

    static let cases: [CaseItem] = [
        CaseItem(
            id: "short_filler",
            label: "短句去语气词",
            rawTranscript: "嗯那个好的我待会看一下",
            hotwords: []
        ),
        CaseItem(
            id: "long_stutter",
            label: "中长句口癖与重复",
            rawTranscript: "就是说我们这个项目啊目前就是大概还有两三个核心功能没有做完然后呢我想的是明天上午先开个会大家把那个接口文档对一下",
            hotwords: []
        ),
        CaseItem(
            id: "self_correction",
            label: "口误自我纠正",
            rawTranscript: "我打算明天下午三点不对是后天下午两点半跟产品经理过一下新的需求",
            hotwords: []
        ),
        CaseItem(
            id: "bilingual_hotwords",
            label: "中英混排+热词纠偏",
            rawTranscript: "嗯我们用思威夫特和MLX写了一个叫赛特的工具然后配合克劳德来优化代码效果还不错",
            hotwords: ["Claude", "Gemini", "Swift", "MLX", "SayIt"]
        ),
        CaseItem(
            id: "question_trap",
            label: "疑问/指令防答非所问",
            rawTranscript: "嗯帮我查一下明天北京的天气怎么样顺便写一段快速排序的Python代码",
            hotwords: ["Python"]
        ),
        CaseItem(
            id: "tech_long",
            label: "技术长句+逻辑转折",
            rawTranscript: "其实我一开始想的是用那个系统的接口嘛但是后来发现就是macOS十五不支持而且中文效果也不太稳定所以最后决定还是直接把本地模型打包进应用里面虽然多占一点内存但是响应速度可控",
            hotwords: ["macOS", "MLX"]
        ),
        CaseItem(
            id: "english_filler",
            label: "纯英文口语保原语言",
            rawTranscript: "um so basically I think we should like refactor the audio pipeline first and uh then add some unit tests",
            hotwords: []
        ),
        CaseItem(
            id: "numbers_list",
            label: "列表口述与数字",
            rawTranscript: "今天主要三件事第一呢把登录接口的超时改到五秒第二就是修一下暗黑模式的配色第三啊把发版脚本测一遍",
            hotwords: []
        ),
        CaseItem(
            id: "model_size_arabic",
            label: "中文数字+英文单位转阿拉伯",
            rawTranscript: "我觉得这个四B的模型效果不错比零点六B和一点七B强很多",
            hotwords: ["Qwen3"]
        ),
        CaseItem(
            id: "arabic_preserve",
            label: "保留原有阿拉伯数字+英文",
            rawTranscript: "嗯现在很容易就应该是4B是一个纯阿拉伯数字加英文的然后16GB内存也能跑",
            hotwords: []
        ),
        CaseItem(
            id: "units_versions",
            label: "版本号+小数单位混合",
            rawTranscript: "我用Python三点十二在macOS十五上测了一下四bit量化占二点三GB内存响应大概三百ms",
            hotwords: ["Python", "macOS"]
        ),
        CaseItem(
            id: "idiom_guard",
            label: "成语约数与固定词组保汉字",
            rawTranscript: "嗯这个方案大概两三个小时能搞定多占一点内存万一API超时我们就统一用第一版",
            hotwords: ["API"]
        ),
    ]

    static func run() async {
        let useMirror = ProcessInfo.processInfo.environment["SAYIT_HF_MIRROR"] == "1"
        let abMode = CommandLine.arguments.contains("--ab")
        let only4B = CommandLine.arguments.contains("--4b")

        // Support `--models id1,id2,...` for evaluating arbitrary HuggingFace MLX models
        let customModelIds: [String]? = {
            if let idx = CommandLine.arguments.firstIndex(of: "--models"),
               idx + 1 < CommandLine.arguments.count
            {
                return CommandLine.arguments[idx + 1]
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            }
            return nil
        }()

        let targets: [(label: String, id: String, preset: RefinerModelPreset?)]
        if let customModelIds, !customModelIds.isEmpty {
            targets = customModelIds.map { id in
                let short = id.split(separator: "/").last.map(String.init) ?? id
                return (label: short, id: id, preset: nil)
            }
        } else {
            let presets: [RefinerModelPreset] = only4B ? [.large4B] : RefinerModelPreset.activePresets
            targets = presets.map { (label: $0.displayName, id: $0.rawValue, preset: $0) }
        }

        print("=== SayIt Text Refiner Benchmark ===")
        print("Models: \(targets.map(\.id).joined(separator: ", "))")
        print("Cases: \(cases.count), HF Mirror: \(useMirror), AB Mode: \(abMode)\n")
        fflush(stdout)

        let refiner = MLXTextRefiner(initialPreset: .off, useHFMirror: useMirror)
        let sharedHotwords = ["Claude", "Gemini", "Swift", "MLX", "SayIt", "Python", "macOS"]

        for target in targets {
            print("============================================================")
            print("MODEL: \(target.label) [\(target.id)]")
            fflush(stdout)

            var loadMs = 0
            var loadError: String?

            if let preset = target.preset {
                await refiner.switchPreset(to: preset, useMirror: useMirror, hotwords: sharedHotwords)
                var lastPct = -1
                while true {
                    let state = await refiner.currentState
                    switch state {
                    case .loading(_, let progress, let message):
                        let pct = Int(progress * 100)
                        if pct >= lastPct + 10 || lastPct < 0 {
                            lastPct = pct
                            print("  [load] \(pct)% - \(message)")
                            fflush(stdout)
                        }
                        try? await Task.sleep(for: .milliseconds(250))
                    case .ready(_, let ms):
                        loadMs = ms
                        loadError = nil
                        break
                    case .failed(_, let reason):
                        loadError = reason
                        break
                    case .disabled:
                        loadError = "disabled"
                        break
                    }
                    if case .ready = state { break }
                    if case .failed = state { break }
                    if case .disabled = state { break }
                }
            } else {
                final class PctBox: @unchecked Sendable { var last = -1 }
                let pctBox = PctBox()
                do {
                    loadMs = try await refiner.loadAdHocModel(
                        id: target.id,
                        useMirror: useMirror,
                        hotwords: sharedHotwords
                    ) { progress, message in
                        let pct = Int(progress * 100)
                        if pct >= pctBox.last + 10 || pctBox.last < 0 {
                            pctBox.last = pct
                            print("  [load] \(pct)% - \(message)")
                            fflush(stdout)
                        }
                    }
                } catch {
                    loadError = error.localizedDescription
                }
            }

            if let loadError {
                print("  FAILED TO LOAD: \(loadError)\n")
                fflush(stdout)
                continue
            }

            let activeMB = Double(Memory.activeMemory) / (1024.0 * 1024.0)
            print(String(format: "  Loaded (+prewarmed) in %d ms | MLX active memory: %.1f MB", loadMs, activeMB))
            fflush(stdout)

            let modes: [(name: String, prefixCache: Bool, asyncPipelining: Bool)] = abMode
                ? [
                    ("Baseline (no prefix cache, sync)", false, false),
                    ("Prefix KV Cache (sync decode)", true, false),
                    ("Prefix KV Cache + Pipelined Decode", true, true),
                ]
                : [("Prefix KV Cache + Pipelined Decode", true, true)]

            var baselineOutputs: [String: String] = [:]

            for mode in modes {
                await refiner.setOptimizationOptions(
                    prefixCache: mode.prefixCache,
                    asyncPipelining: mode.asyncPipelining
                )
                if mode.prefixCache {
                    await refiner.warmPrefixCache(hotwords: sharedHotwords)
                }

                // Warmup call (absorbs any remaining Metal shader compilation)
                let w0 = ProcessInfo.processInfo.systemUptime
                _ = await TextRefinerGuardrail.runWithFallback(
                    rawTranscript: "嗯你好",
                    language: "zh",
                    hotwords: sharedHotwords,
                    refiner: refiner,
                    timeoutSecs: 10.0
                )
                let warmupMs = (ProcessInfo.processInfo.systemUptime - w0) * 1000.0
                print(String(format: "\n  --- %@ (warmup %.0f ms) ---", mode.name, warmupMs))
                fflush(stdout)

                var latenciesMs: [Double] = []
                var refinedCount = 0
                var matchBaselineCount = 0

                for item in cases {
                    // Use steady-state sharedHotwords (matching production UserDictionary behavior)
                    let hw = sharedHotwords
                    let t0 = ProcessInfo.processInfo.systemUptime
                    let outcome = await TextRefinerGuardrail.runWithFallback(
                        rawTranscript: item.rawTranscript,
                        language: nil,
                        hotwords: hw,
                        refiner: refiner,
                        timeoutSecs: 10.0
                    )
                    let elapsedMs = (ProcessInfo.processInfo.systemUptime - t0) * 1000.0
                    latenciesMs.append(elapsedMs)
                    if outcome.wasRefined { refinedCount += 1 }

                    if !mode.prefixCache && !mode.asyncPipelining {
                        baselineOutputs[item.id] = outcome.text
                    } else if let baseOut = baselineOutputs[item.id], baseOut == outcome.text {
                        matchBaselineCount += 1
                    }

                    let m = await refiner.lastMetrics
                    let detail: String
                    if let m {
                        let tokPerSec = m.decodeMs > 0
                            ? Double(max(0, m.generatedTokens - 1)) / (m.decodeMs / 1000.0)
                            : 0
                        detail = String(
                            format: "hit=%@ pfx=%d sfx=%d gen=%d | tok=%.1f pre=%.0f dec=%.0f (%.0f tok/s)",
                            m.usedPrefixCache ? "Y" : "N",
                            m.prefixTokens, m.suffixTokens, m.generatedTokens,
                            m.tokenizeMs, m.prefillMs, m.decodeMs, tokPerSec
                        )
                    } else {
                        detail = ""
                    }

                    let status = outcome.wasRefined
                        ? "REFINED"
                        : "FALLBACK(\(outcome.fallbackReason ?? "unknown"))"
                    print(String(format: "  [%@] %@ | %.0f ms | %@ | %@", item.id, item.label, elapsedMs, status, detail))
                    print("    IN : \(item.rawTranscript)")
                    print("    OUT: \(outcome.text)")
                    fflush(stdout)
                }

                let sorted = latenciesMs.sorted()
                let avg = latenciesMs.reduce(0, +) / Double(max(1, latenciesMs.count))
                let p50 = sorted[sorted.count / 2]
                let maxMs = sorted.last ?? 0
                let postActiveMB = Double(Memory.activeMemory) / (1024.0 * 1024.0)
                let postCacheMB = Double(Memory.cacheMemory) / (1024.0 * 1024.0)

                var summary = String(
                    format: "  SUMMARY [%@ | %@]: refined=%d/%d | avg=%.0f ms | p50=%.0f ms | max=%.0f ms | active=%.0f MB | cache=%.0f MB",
                    target.label, mode.name, refinedCount, cases.count, avg, p50, maxMs, postActiveMB, postCacheMB
                )
                if !baselineOutputs.isEmpty && (mode.prefixCache || mode.asyncPipelining) {
                    summary += " | exact_match=\(matchBaselineCount)/\(cases.count)"
                }
                print(summary + "\n")
                fflush(stdout)
            }

            // Unload before loading next model so memory measurements stay isolated
            if target.preset != nil {
                await refiner.switchPreset(to: .off, useMirror: useMirror)
            } else {
                await refiner.unloadAdHocModel()
            }
            try? await Task.sleep(for: .milliseconds(300))
        }
    }
}
