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
    ]

    static func run() async {
        let useMirror = ProcessInfo.processInfo.environment["SAYIT_HF_MIRROR"] == "1"
        let presets = RefinerModelPreset.activePresets
        print("=== SayIt Text Refiner Benchmark ===")
        print("Presets: \(presets.map(\.rawValue).joined(separator: ", "))")
        print("Cases: \(cases.count), HF Mirror: \(useMirror)\n")
        fflush(stdout)

        let refiner = MLXTextRefiner(initialPreset: .off, useHFMirror: useMirror)

        for preset in presets {
            print("============================================================")
            print("MODEL: \(preset.displayName) [\(preset.rawValue)]")
            fflush(stdout)

            await refiner.switchPreset(to: preset, useMirror: useMirror)

            var loadMs = 0
            var loadError: String?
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

            if let loadError {
                print("  FAILED TO LOAD: \(loadError)\n")
                fflush(stdout)
                continue
            }

            let activeMB = Double(Memory.activeMemory) / (1024.0 * 1024.0)
            print(String(format: "  Loaded in %d ms | MLX active memory: %.1f MB", loadMs, activeMB))
            fflush(stdout)

            // Warmup call (absorbs first-run Metal shader compilation)
            let w0 = ProcessInfo.processInfo.systemUptime
            _ = await TextRefinerGuardrail.runWithFallback(
                rawTranscript: "嗯你好",
                language: "zh",
                hotwords: [],
                refiner: refiner,
                timeoutSecs: 10.0
            )
            let warmupMs = (ProcessInfo.processInfo.systemUptime - w0) * 1000.0
            print(String(format: "  Warmup: %.0f ms", warmupMs))
            fflush(stdout)

            var latenciesMs: [Double] = []
            var refinedCount = 0

            for item in cases {
                let t0 = ProcessInfo.processInfo.systemUptime
                let outcome = await TextRefinerGuardrail.runWithFallback(
                    rawTranscript: item.rawTranscript,
                    language: nil,
                    hotwords: item.hotwords,
                    refiner: refiner,
                    timeoutSecs: 10.0
                )
                let elapsedMs = (ProcessInfo.processInfo.systemUptime - t0) * 1000.0
                latenciesMs.append(elapsedMs)
                if outcome.wasRefined { refinedCount += 1 }

                let status = outcome.wasRefined
                    ? "REFINED"
                    : "FALLBACK(\(outcome.fallbackReason ?? "unknown"))"
                print(String(format: "  [%@] %@ | %.0f ms | %@", item.id, item.label, elapsedMs, status))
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

            print(String(
                format: "  SUMMARY [%@]: refined=%d/%d | avg=%.0f ms | p50=%.0f ms | max=%.0f ms | active=%.0f MB | cache=%.0f MB\n",
                preset.shortName, refinedCount, cases.count, avg, p50, maxMs, postActiveMB, postCacheMB
            ))
            fflush(stdout)

            // Unload before loading next preset so memory measurements stay isolated
            await refiner.switchPreset(to: .off, useMirror: useMirror)
            try? await Task.sleep(for: .milliseconds(300))
        }
    }
}
