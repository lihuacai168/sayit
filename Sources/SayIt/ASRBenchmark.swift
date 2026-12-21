import AVFoundation
import Darwin
import Foundation
import MLX
@preconcurrency import Qwen3ASR
import SayItCore

/// CLI benchmark runner (`SayIt --benchmark-asr <modelId> <manifestPath>`) that evaluates
/// a single Qwen3-ASR model in an isolated process so memory (MLX active/peak + macOS phys_footprint),
/// load time, latency/RTF, and transcription outputs are measured cleanly without cross-model residue.
enum ASRBenchmark {
    struct CaseItem: Decodable, Sendable {
        let id: String
        let label: String
        let wavPath: String
        let language: String?
        let hotwords: String?
        let reference: String
    }

    struct CaseResult: Encodable, Sendable {
        let id: String
        let label: String
        let audioDurationSecs: Double
        let elapsedMs: Double
        let rtf: Double
        let output: String
        let reference: String
    }

    struct BenchmarkReport: Encodable, Sendable {
        let modelId: String
        let loadMs: Int
        let warmupMs: Double
        let postLoadActiveMB: Double
        let postLoadPhysMB: Double
        let postRunActiveMB: Double
        let postRunPeakMB: Double
        let postRunCacheMB: Double
        let postRunPhysMB: Double
        let avgLatencyMs: Double
        let p50LatencyMs: Double
        let avgRTF: Double
        let cases: [CaseResult]
    }

    static func run(args: [String]) async {
        guard let flagIdx = args.firstIndex(of: "--benchmark-asr"),
              flagIdx + 2 < args.count
        else {
            fputs("Usage: SayIt --benchmark-asr <modelId> <manifest.json>\n", stderr)
            return
        }

        let modelId = args[flagIdx + 1]
        let manifestPath = args[flagIdx + 2]
        let useMirror = ProcessInfo.processInfo.environment["SAYIT_HF_MIRROR"] == "1"
        if useMirror {
            setenv("HF_ENDPOINT", "https://hf-mirror.com", 1)
        }

        do {
            let manifestData = try Data(contentsOf: URL(fileURLWithPath: manifestPath))
            let items = try JSONDecoder().decode([CaseItem].self, from: manifestData)

            var audioById: [String: ([Float], Double)] = [:]
            for item in items {
                let (samples, dur) = try loadMono16kWAV(path: item.wavPath)
                audioById[item.id] = (samples, dur)
            }

            print("=== SayIt ASR Benchmark ===")
            print("Model: \(modelId) | Cases: \(items.count) | HF Mirror: \(useMirror)")
            fflush(stdout)

            let localSnapshot = findExistingHuggingFaceSnapshot(modelId: modelId)
            if let localSnapshot {
                print("  Using local HF snapshot: \(localSnapshot.path)")
            } else {
                print("  Downloading/loading via speech-swift cache...")
            }
            fflush(stdout)

            let tLoad = ProcessInfo.processInfo.systemUptime
            let progressLock = NSLock()
            final class PctBox: @unchecked Sendable { var value = -1 }
            let lastPct = PctBox()
            let model = try await Qwen3ASRModel.fromPretrained(
                modelId: modelId,
                cacheDir: localSnapshot,
                offlineMode: localSnapshot != nil
            ) { progress, status in
                let pct = Int(progress * 100)
                let shouldPrint: Bool = progressLock.withLock {
                    if pct >= lastPct.value + 10 || lastPct.value < 0 {
                        lastPct.value = pct
                        return true
                    }
                    return false
                }
                if shouldPrint {
                    print("  [load] \(pct)% - \(status)")
                    fflush(stdout)
                }
            }
            let loadMs = Int((ProcessInfo.processInfo.systemUptime - tLoad) * 1000)

            let postLoadSnap = Memory.snapshot()
            let postLoadActiveMB = Double(postLoadSnap.activeMemory) / 1_048_576.0
            let postLoadPhysMB = currentPhysicalFootprintMB()
            print(String(
                format: "  Loaded in %d ms | MLX active=%.1f MB | macOS phys=%.1f MB",
                loadMs, postLoadActiveMB, postLoadPhysMB
            ))
            fflush(stdout)

            // Warmup on first clip (absorbs Metal shader compilation)
            var warmupMs = 0.0
            if let first = items.first, let (samples, _) = audioById[first.id] {
                let tw = ProcessInfo.processInfo.systemUptime
                _ = try model.transcribeThrowing(
                    audio: samples,
                    sampleRate: AudioProcessing.sampleRate,
                    options: Qwen3DecodingOptions(language: first.language, context: first.hotwords)
                )
                warmupMs = (ProcessInfo.processInfo.systemUptime - tw) * 1000.0
                print(String(format: "  Warmup: %.0f ms", warmupMs))
                fflush(stdout)
            }

            var results: [CaseResult] = []
            for item in items {
                guard let (samples, dur) = audioById[item.id] else { continue }
                let compacted = AudioProcessing.compactAudioSilence(samples)
                let options = Qwen3DecodingOptions(
                    language: item.language,
                    context: item.hotwords
                )
                let t0 = ProcessInfo.processInfo.systemUptime
                let text = try model.transcribeThrowing(
                    audio: compacted,
                    sampleRate: AudioProcessing.sampleRate,
                    options: options
                ).trimmingCharacters(in: .whitespacesAndNewlines)
                let elapsedMs = (ProcessInfo.processInfo.systemUptime - t0) * 1000.0
                let rtf = dur > 0 ? (elapsedMs / 1000.0) / dur : 0

                results.append(CaseResult(
                    id: item.id,
                    label: item.label,
                    audioDurationSecs: dur,
                    elapsedMs: elapsedMs,
                    rtf: rtf,
                    output: text,
                    reference: item.reference
                ))

                print(String(
                    format: "  [%@] %@ | audio=%.2fs | %.0f ms | RTF=%.3f",
                    item.id, item.label, dur, elapsedMs, rtf
                ))
                print("    OUT: \(text)")
                fflush(stdout)
            }

            let postRunSnap = Memory.snapshot()
            let postRunActiveMB = Double(postRunSnap.activeMemory) / 1_048_576.0
            let postRunPeakMB = Double(postRunSnap.peakMemory) / 1_048_576.0
            let postRunCacheMB = Double(postRunSnap.cacheMemory) / 1_048_576.0
            let postRunPhysMB = currentPhysicalFootprintMB()

            let latencies = results.map(\.elapsedMs).sorted()
            let avgLatency = latencies.reduce(0, +) / Double(max(1, latencies.count))
            let p50Latency = latencies.isEmpty ? 0 : latencies[latencies.count / 2]
            let avgRTF = results.map(\.rtf).reduce(0, +) / Double(max(1, results.count))

            print(String(
                format: "  SUMMARY [%@]: avg=%.0f ms | p50=%.0f ms | avgRTF=%.3f | active=%.1f MB | peak=%.1f MB | cache=%.1f MB | phys=%.1f MB",
                modelId, avgLatency, p50Latency, avgRTF,
                postRunActiveMB, postRunPeakMB, postRunCacheMB, postRunPhysMB
            ))

            let report = BenchmarkReport(
                modelId: modelId,
                loadMs: loadMs,
                warmupMs: warmupMs,
                postLoadActiveMB: postLoadActiveMB,
                postLoadPhysMB: postLoadPhysMB,
                postRunActiveMB: postRunActiveMB,
                postRunPeakMB: postRunPeakMB,
                postRunCacheMB: postRunCacheMB,
                postRunPhysMB: postRunPhysMB,
                avgLatencyMs: avgLatency,
                p50LatencyMs: p50Latency,
                avgRTF: avgRTF,
                cases: results
            )
            let encoder = JSONEncoder()
            if let jsonData = try? encoder.encode(report),
               let jsonStr = String(data: jsonData, encoding: .utf8)
            {
                print("JSON_RESULT:\(jsonStr)")
            }
            fflush(stdout)
        } catch {
            fputs("ASRBenchmark error: \(error)\n", stderr)
            fflush(stderr)
        }
    }

    private static func loadMono16kWAV(path: String) throws -> ([Float], Double) {
        let url = URL(fileURLWithPath: path)
        let file = try AVAudioFile(forReading: url)
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: file.processingFormat.sampleRate,
            channels: file.processingFormat.channelCount,
            interleaved: false
        )!
        let frameCount = AVAudioFrameCount(file.length)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            throw NSError(domain: "ASRBenchmark", code: 1, userInfo: [NSLocalizedDescriptionKey: "Cannot allocate audio buffer"])
        }
        try file.read(into: buffer)
        guard let ptr = buffer.floatChannelData?[0] else {
            throw NSError(domain: "ASRBenchmark", code: 2, userInfo: [NSLocalizedDescriptionKey: "Missing float channel data"])
        }
        let samples = Array(UnsafeBufferPointer(start: ptr, count: Int(buffer.frameLength)))
        let duration = Double(samples.count) / file.processingFormat.sampleRate
        return (samples, duration)
    }

    private static func currentPhysicalFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / 1_048_576.0
    }

    private static func findExistingHuggingFaceSnapshot(modelId: String) -> URL? {
        let fm = FileManager.default
        let sanitized = "models--" + modelId.replacingOccurrences(of: "/", with: "--")
        let snapshotsRoot = fm.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/huggingface/hub")
            .appendingPathComponent(sanitized)
            .appendingPathComponent("snapshots")

        guard let entries = try? fm.contentsOfDirectory(
            at: snapshotsRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        for dir in entries {
            let config = dir.appendingPathComponent("config.json")
            let vocab = dir.appendingPathComponent("vocab.json")
            if fm.fileExists(atPath: config.path), fm.fileExists(atPath: vocab.path) {
                return dir
            }
        }
        return nil
    }
}
