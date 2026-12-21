import Foundation
import HuggingFace
import MLX
import MLXLLM
import MLXLMCommon
import SayItCore
import Tokenizers

/// Actor-isolated in-process MLXLLM Text Refiner supporting Qwen3 4-bit presets
/// with thinking mode explicitly disabled (`enable_thinking: false`),
/// persistent system-prompt Prefix KV Cache, and async-pipelined greedy decode.
public actor MLXTextRefiner: TextRefiner {
    public enum LoadState: Sendable, Equatable {
        case disabled
        case loading(preset: RefinerModelPreset, progress: Double, message: String)
        case ready(preset: RefinerModelPreset, loadMs: Int)
        case failed(preset: RefinerModelPreset, reason: String)

        public var isReady: Bool {
            if case .ready = self { return true }
            return false
        }

        public var preset: RefinerModelPreset {
            switch self {
            case .disabled:
                return .off
            case .loading(let p, _, _), .ready(let p, _), .failed(let p, _):
                return p
            }
        }
    }

    public struct RefineMetrics: Sendable, Equatable {
        public let usedPrefixCache: Bool
        public let prefixTokens: Int
        public let suffixTokens: Int
        public let generatedTokens: Int
        public let tokenizeMs: Double
        public let prefillMs: Double
        public let decodeMs: Double
        public let totalMs: Double
    }

    public enum RefinerError: LocalizedError {
        case disabled
        case notReady

        public var errorDescription: String? {
            switch self {
            case .disabled:
                return "文本精修未开启"
            case .notReady:
                return "精修模型尚未就绪"
            }
        }
    }

    /// How the dynamic user suffix can be tokenized without re-running the Jinja template.
    private enum FastTokenizeMode: Sendable {
        /// Prefix includes `<transcript>\n`; dynamic suffix is `encode("\(raw)\n</transcript>") + assistantHeaderTokens`.
        case transcriptOpeningCached
        /// Prefix stops before `<transcript>\n`; dynamic suffix is `encode(userPrompt) + assistantHeaderTokens`.
        case userMessageStartCached
        /// Fall back to `applyChatTemplate` and slice after `prefixTokens`.
        case templateFallback
    }

    /// Cached static system-prompt prefix KV tensors + template framing tokens.
    /// Exclusively owned and mutated under `MLXTextRefiner` actor isolation.
    private final class PrefixCacheEntry: @unchecked Sendable {
        let systemPrompt: String
        let prefixTokens: [Int]
        let assistantHeaderTokens: [Int]
        let fastMode: FastTokenizeMode
        let isTrimmable: Bool
        let cache: [KVCache]

        init(
            systemPrompt: String,
            prefixTokens: [Int],
            assistantHeaderTokens: [Int],
            fastMode: FastTokenizeMode,
            isTrimmable: Bool,
            cache: [KVCache]
        ) {
            self.systemPrompt = systemPrompt
            self.prefixTokens = prefixTokens
            self.assistantHeaderTokens = assistantHeaderTokens
            self.fastMode = fastMode
            self.isTrimmable = isTrimmable
            self.cache = cache
        }

        var isIntact: Bool {
            guard !prefixTokens.isEmpty else { return false }
            if isTrimmable {
                return cache.allSatisfy { $0.offset == prefixTokens.count }
            }
            // Hybrid caches (e.g. Qwen3.5 MambaCache + KVCacheSimple) are kept immutable
            // and cloned via `.copy()` per call; verify all trimmable layers stay at prefix length.
            return cache.allSatisfy { !$0.isTrimmable || $0.offset == prefixTokens.count }
        }
    }

    private struct GenerationPassResult: Sendable {
        let text: String
        let metrics: RefineMetrics
    }

    private var activePreset: RefinerModelPreset
    private var useHFMirror: Bool
    private var defaultHotwords: [String]
    private var container: ModelContainer?
    private var loadedPreset: RefinerModelPreset?
    private var adHocModelId: String?
    private var prefixCache: PrefixCacheEntry?
    private var loadingTask: Task<Void, Error>?
    private var state: LoadState
    private let onStateChange: (@Sendable (LoadState) -> Void)?

    // Optimization toggles (both enabled in production; configurable for benchmarking)
    private var enablePrefixCache: Bool = true
    private var enableAsyncPipelining: Bool = true
    private var _lastMetrics: RefineMetrics?

    public init(
        initialPreset: RefinerModelPreset = .off,
        useHFMirror: Bool = false,
        initialHotwords: [String] = [],
        onStateChange: (@Sendable (LoadState) -> Void)? = nil
    ) {
        self.activePreset = initialPreset
        self.useHFMirror = useHFMirror
        self.defaultHotwords = Array(initialHotwords.prefix(TextRefinerPrompt.maxHotwords))
        self.state = initialPreset.isEnabled
            ? .loading(preset: initialPreset, progress: 0.0, message: "等待加载 \(initialPreset.shortName)...")
            : .disabled
        self.onStateChange = onStateChange
        Memory.cacheLimit = 512 * 1024 * 1024
    }

    public var currentState: LoadState { state }
    public var currentPreset: RefinerModelPreset { activePreset }
    public var lastMetrics: RefineMetrics? { _lastMetrics }

    public func setOptimizationOptions(
        prefixCache: Bool = true,
        asyncPipelining: Bool = true
    ) {
        self.enablePrefixCache = prefixCache
        self.enableAsyncPipelining = asyncPipelining
        if !prefixCache {
            self.prefixCache = nil
        }
    }

    private func setState(_ newState: LoadState) {
        state = newState
        onStateChange?(newState)
    }

    /// Preloads the active preset if enabled. Safe to call multiple times.
    public func preload(hotwords: [String]? = nil) {
        if let hotwords {
            self.defaultHotwords = Array(hotwords.prefix(TextRefinerPrompt.maxHotwords))
        }
        guard activePreset.isEnabled else {
            setState(.disabled)
            return
        }
        if container != nil, loadedPreset == activePreset { return }
        if loadingTask != nil { return }
        startLoadingTask(preset: activePreset, useMirror: useHFMirror)
    }

    /// Pre-warms the Prefix KV Cache for the given hotwords if the model is already loaded.
    public func warmPrefixCache(hotwords: [String]) async {
        let clamped = Array(hotwords.prefix(TextRefinerPrompt.maxHotwords))
        self.defaultHotwords = clamped
        guard enablePrefixCache, let container, (loadedPreset == activePreset || adHocModelId != nil) else { return }
        let systemPrompt = TextRefinerPrompt.systemPrompt(hotwords: clamped)
        if let existing = prefixCache, existing.systemPrompt == systemPrompt, existing.isIntact {
            return
        }
        if let entry = try? await Self.buildAndWarmPrefixCache(
            container: container,
            systemPrompt: systemPrompt,
            warmDecodeShader: false
        ) {
            if loadedPreset == activePreset || adHocModelId != nil {
                self.prefixCache = entry
            }
        }
    }

    /// Loads an arbitrary HuggingFace MLX model ID for CLI benchmarking without altering presets.
    public func loadAdHocModel(
        id: String,
        useMirror: Bool,
        hotwords: [String] = [],
        onProgress: (@Sendable (Double, String) -> Void)? = nil
    ) async throws -> Int {
        loadingTask?.cancel()
        loadingTask = nil
        unloadModel()

        let clampedHotwords = Array(hotwords.prefix(TextRefinerPrompt.maxHotwords))
        self.defaultHotwords = clampedHotwords

        let t0 = ProcessInfo.processInfo.systemUptime
        let downloader = RefinerHubDownloader(useHFMirror: useMirror)
        let tokenizerLoader = RefinerTokenizerLoader()
        let configuration = LLMModelFactory.shared.configuration(id: id)

        let loaded = try await LLMModelFactory.shared.loadContainer(
            from: downloader,
            using: tokenizerLoader,
            configuration: configuration
        ) { progress in
            let frac = max(0.0, min(0.92, progress.fractionCompleted * 0.92))
            let msg = frac > 0.0 && frac < 0.92
                ? String(format: "正在下载 %@... %.0f%%", id, frac * 100)
                : "正在加载 \(id)..."
            onProgress?(frac, msg)
        }

        var warmed: PrefixCacheEntry?
        if enablePrefixCache {
            onProgress?(0.95, "正在预热 \(id)...")
            let systemPrompt = TextRefinerPrompt.systemPrompt(hotwords: clampedHotwords)
            warmed = try await Self.buildAndWarmPrefixCache(
                container: loaded,
                systemPrompt: systemPrompt,
                warmDecodeShader: true
            )
        }

        let loadMs = Int((ProcessInfo.processInfo.systemUptime - t0) * 1000)
        self.container = loaded
        self.prefixCache = warmed
        self.adHocModelId = id
        self.loadedPreset = nil
        return loadMs
    }

    /// Releases any loaded ad-hoc benchmark model and clears MLX cache.
    public func unloadAdHocModel() {
        unloadModel()
    }

    /// Switches to a new preset or disables refinement and releases model memory immediately.
    public func switchPreset(to preset: RefinerModelPreset, useMirror: Bool, hotwords: [String]? = nil) {
        self.useHFMirror = useMirror
        if let hotwords {
            self.defaultHotwords = Array(hotwords.prefix(TextRefinerPrompt.maxHotwords))
        }

        if preset == activePreset {
            if !preset.isEnabled {
                unloadModel()
                setState(.disabled)
                return
            }
            if container != nil, loadedPreset == preset {
                return
            }
            if loadingTask != nil {
                return
            }
        }

        loadingTask?.cancel()
        loadingTask = nil
        activePreset = preset

        guard preset.isEnabled else {
            unloadModel()
            setState(.disabled)
            return
        }

        if loadedPreset != preset {
            unloadModel()
        }

        startLoadingTask(preset: preset, useMirror: useMirror)
    }

    /// Retries loading the currently selected preset.
    public func retryLoad(useMirror: Bool, hotwords: [String]? = nil) {
        self.useHFMirror = useMirror
        if let hotwords {
            self.defaultHotwords = Array(hotwords.prefix(TextRefinerPrompt.maxHotwords))
        }
        guard activePreset.isEnabled else {
            unloadModel()
            setState(.disabled)
            return
        }
        loadingTask?.cancel()
        loadingTask = nil
        unloadModel()
        startLoadingTask(preset: activePreset, useMirror: useMirror)
    }

    public func setUseHFMirror(_ enabled: Bool) {
        self.useHFMirror = enabled
    }

    /// Refines a Raw Transcript if the model is loaded and ready.
    /// Throws immediately if disabled or still downloading/loading so the caller falls back
    /// to Raw Transcript without stalling dictation.
    public func refine(_ request: RefineRequest) async throws -> String {
        guard activePreset.isEnabled || adHocModelId != nil else {
            throw RefinerError.disabled
        }
        guard let container, (loadedPreset == activePreset || adHocModelId != nil) else {
            throw RefinerError.notReady
        }

        let tStart = ProcessInfo.processInfo.systemUptime
        let systemPrompt = TextRefinerPrompt.systemPrompt(hotwords: request.hotwords)
        let userPrompt = TextRefinerPrompt.userPrompt(rawTranscript: request.rawTranscript)
        let maxTokens = TextRefinerGuardrail.computeMaxTokens(for: request.rawTranscript)

        // Ensure Prefix KV Cache matches the current systemPrompt (including hotwords)
        let activeEntry: PrefixCacheEntry?
        let cacheHit: Bool
        if enablePrefixCache {
            if let existing = prefixCache, existing.systemPrompt == systemPrompt, existing.isIntact {
                activeEntry = existing
                cacheHit = true
            } else {
                let built = try await Self.buildAndWarmPrefixCache(
                    container: container,
                    systemPrompt: systemPrompt,
                    warmDecodeShader: false
                )
                self.prefixCache = built
                activeEntry = built
                cacheHit = false
            }
        } else {
            activeEntry = nil
            cacheHit = false
        }

        try Task.checkCancellation()

        let rawTranscript = request.rawTranscript
        let usePipelining = enableAsyncPipelining

        let pass = try await container.perform { context -> GenerationPassResult in
            let tokStart = ProcessInfo.processInfo.systemUptime

            let tokenizer = context.tokenizer
            let model = context.model
            let stopTokenIds = Self.buildStopTokenIds(
                configuration: context.configuration,
                tokenizer: tokenizer
            )

            // Determine tokens to prefill and working KV cache
            let prefillTokens: [Int]
            let workingCache: [KVCache]
            let prefixCount: Int
            let shouldTrimWorkingCache: Bool

            if let entry = activeEntry, entry.isIntact {
                let suffix: [Int]
                let matchedPrefix: Bool

                // Guard against leading newline/whitespace merging across `>\n` boundary
                let hasLeadingWhitespace = rawTranscript.first?.isWhitespace == true ||
                    rawTranscript.first?.isNewline == true

                switch entry.fastMode {
                case .transcriptOpeningCached where !hasLeadingWhitespace:
                    let bodyTokens = tokenizer.encode(
                        text: "\(rawTranscript)\n</transcript>",
                        addSpecialTokens: false
                    )
                    suffix = bodyTokens + entry.assistantHeaderTokens
                    matchedPrefix = true
                case .userMessageStartCached:
                    let userTokens = tokenizer.encode(text: userPrompt, addSpecialTokens: false)
                    suffix = userTokens + entry.assistantHeaderTokens
                    matchedPrefix = true
                default:
                    let fullTokens = try tokenizer.applyChatTemplate(
                        messages: [
                            ["role": "system", "content": systemPrompt],
                            ["role": "user", "content": userPrompt],
                        ],
                        tools: nil,
                        additionalContext: ["enable_thinking": false]
                    )
                    if fullTokens.starts(with: entry.prefixTokens) {
                        suffix = Array(fullTokens[entry.prefixTokens.count...])
                        matchedPrefix = true
                    } else {
                        suffix = fullTokens
                        matchedPrefix = false
                    }
                }

                if matchedPrefix {
                    prefillTokens = suffix
                    if entry.isTrimmable {
                        workingCache = entry.cache
                        shouldTrimWorkingCache = true
                    } else {
                        workingCache = entry.cache.map { $0.copy() }
                        shouldTrimWorkingCache = false
                    }
                    prefixCount = entry.prefixTokens.count
                } else {
                    prefillTokens = suffix
                    workingCache = model.newCache(parameters: nil)
                    prefixCount = 0
                    shouldTrimWorkingCache = false
                }
            } else {
                prefillTokens = try tokenizer.applyChatTemplate(
                    messages: [
                        ["role": "system", "content": systemPrompt],
                        ["role": "user", "content": userPrompt],
                    ],
                    tools: nil,
                    additionalContext: ["enable_thinking": false]
                )
                workingCache = model.newCache(parameters: nil)
                prefixCount = 0
                shouldTrimWorkingCache = false
            }

            let tokEnd = ProcessInfo.processInfo.systemUptime

            defer {
                Stream().synchronize()
                if shouldTrimWorkingCache && prefixCount > 0 {
                    for layerCache in workingCache {
                        let extra = layerCache.offset - prefixCount
                        if extra > 0 {
                            layerCache.trim(extra)
                        }
                    }
                }
            }

            guard !prefillTokens.isEmpty else {
                let totalMs = (ProcessInfo.processInfo.systemUptime - tStart) * 1000.0
                return GenerationPassResult(
                    text: "",
                    metrics: RefineMetrics(
                        usedPrefixCache: cacheHit && prefixCount > 0,
                        prefixTokens: prefixCount,
                        suffixTokens: 0,
                        generatedTokens: 0,
                        tokenizeMs: (tokEnd - tokStart) * 1000.0,
                        prefillMs: 0,
                        decodeMs: 0,
                        totalMs: totalMs
                    )
                )
            }

            // Prefill dynamic suffix (in 512-token chunks if long)
            let prefillStart = ProcessInfo.processInfo.systemUptime
            var modelState: LMOutput.State?
            let prefillStepSize = 512
            var pOffset = 0
            while prefillTokens.count - pOffset > prefillStepSize {
                if Task.isCancelled { throw CancellationError() }
                let end = pOffset + prefillStepSize
                let chunk = Array(prefillTokens[pOffset..<end])
                let out = model(
                    LMInput.Text(tokens: MLXArray(chunk).reshaped([1, chunk.count])),
                    cache: workingCache,
                    state: modelState
                )
                modelState = out.state
                asyncEval(workingCache)
                pOffset = end
            }

            let tailChunk = Array(prefillTokens[pOffset...])
            let prefillOut = model(
                LMInput.Text(tokens: MLXArray(tailChunk).reshaped([1, tailChunk.count])),
                cache: workingCache,
                state: modelState
            )
            modelState = prefillOut.state
            var pendingToken = argMax(prefillOut.logits[0..., -1, 0...], axis: -1)
            asyncEval(pendingToken)

            var generatedTokens: [Int] = []
            generatedTokens.reserveCapacity(min(maxTokens, max(32, prefillTokens.count)))

            let prefillEnd: Double
            let decodeStart: Double

            if usePipelining {
                // Double-buffered asyncEval pipelining (matches MLX TokenIterator):
                // enqueue token N+1 on GPU BEFORE synchronizing token N to CPU so
                // 36-layer CPU graph construction overlaps with GPU Metal execution.
                var firstTokenMeasured = false
                var measuredPrefillEnd = prefillStart

                while generatedTokens.count < maxTokens {
                    if Task.isCancelled { throw CancellationError() }

                    let previousToken = pendingToken
                    let willContinue = (generatedTokens.count + 1) < maxTokens
                    if willContinue {
                        let stepOut = model(
                            LMInput.Text(tokens: previousToken.reshaped([1, 1])),
                            cache: workingCache,
                            state: modelState
                        )
                        modelState = stepOut.state
                        let nextToken = argMax(stepOut.logits[0..., -1, 0...], axis: -1)
                        asyncEval(nextToken)
                        pendingToken = nextToken
                    }

                    let tokenId = previousToken.item(Int.self)
                    if !firstTokenMeasured {
                        measuredPrefillEnd = ProcessInfo.processInfo.systemUptime
                        firstTokenMeasured = true
                    }

                    if stopTokenIds.contains(tokenId) {
                        break
                    }
                    generatedTokens.append(tokenId)
                }

                prefillEnd = firstTokenMeasured ? measuredPrefillEnd : ProcessInfo.processInfo.systemUptime
                decodeStart = prefillEnd
            } else {
                // Synchronous single-token fallback (for benchmarking)
                eval(pendingToken)
                let firstToken = pendingToken.item(Int.self)
                prefillEnd = ProcessInfo.processInfo.systemUptime
                decodeStart = prefillEnd

                if !stopTokenIds.contains(firstToken), maxTokens > 0 {
                    generatedTokens.append(firstToken)
                    var lastToken = firstToken
                    while generatedTokens.count < maxTokens {
                        if Task.isCancelled { throw CancellationError() }
                        let stepOut = model(
                            LMInput.Text(tokens: MLXArray([lastToken]).reshaped([1, 1])),
                            cache: workingCache,
                            state: modelState
                        )
                        modelState = stepOut.state
                        let nextArr = argMax(stepOut.logits[0..., -1, 0...], axis: -1)
                        eval(nextArr)
                        let nextToken = nextArr.item(Int.self)
                        if stopTokenIds.contains(nextToken) {
                            break
                        }
                        generatedTokens.append(nextToken)
                        lastToken = nextToken
                    }
                }
            }

            let decodeEnd = ProcessInfo.processInfo.systemUptime
            let outputText = tokenizer.decode(tokenIds: generatedTokens, skipSpecialTokens: true)
            let totalMs = (ProcessInfo.processInfo.systemUptime - tStart) * 1000.0

            let metrics = RefineMetrics(
                usedPrefixCache: cacheHit && prefixCount > 0,
                prefixTokens: prefixCount,
                suffixTokens: prefillTokens.count,
                generatedTokens: generatedTokens.count,
                tokenizeMs: (tokEnd - tokStart) * 1000.0,
                prefillMs: (prefillEnd - prefillStart) * 1000.0,
                decodeMs: (decodeEnd - decodeStart) * 1000.0,
                totalMs: totalMs
            )

            return GenerationPassResult(
                text: outputText,
                metrics: metrics
            )
        }

        self._lastMetrics = pass.metrics
        return pass.text
    }

    private func unloadModel() {
        prefixCache = nil
        container = nil
        loadedPreset = nil
        adHocModelId = nil
        Memory.clearCache()
    }

    private func startLoadingTask(preset: RefinerModelPreset, useMirror: Bool) {
        let initialMsg = "正在准备精修模型 \(preset.shortName)..."
        setState(.loading(preset: preset, progress: 0.0, message: initialMsg))
        let hotwordsSnapshot = defaultHotwords
        let shouldPrewarmPrefix = enablePrefixCache

        let task = Task<Void, Error>(priority: .utility) {
            do {
                let t0 = ProcessInfo.processInfo.systemUptime
                let downloader = RefinerHubDownloader(useHFMirror: useMirror)
                let tokenizerLoader = RefinerTokenizerLoader()
                let configuration = LLMModelFactory.shared.configuration(id: preset.rawValue)

                let loaded = try await LLMModelFactory.shared.loadContainer(
                    from: downloader,
                    using: tokenizerLoader,
                    configuration: configuration
                ) { [weak self] progress in
                    let fraction = max(0.0, min(0.92, progress.fractionCompleted * 0.92))
                    let msg: String
                    if fraction > 0.0 && fraction < 0.92 {
                        msg = String(format: "正在下载 %@... %.0f%%", preset.shortName, fraction * 100)
                    } else {
                        msg = "正在加载 \(preset.shortName)..."
                    }
                    Task.detached { [weak self] in
                        await self?.reportProgress(preset: preset, progress: fraction, message: msg)
                    }
                }

                try Task.checkCancellation()

                var warmedPrefix: PrefixCacheEntry?
                if shouldPrewarmPrefix {
                    self.reportProgress(preset: preset, progress: 0.95, message: "正在预热 \(preset.shortName)...")
                    let systemPrompt = TextRefinerPrompt.systemPrompt(hotwords: hotwordsSnapshot)
                    warmedPrefix = try? await Self.buildAndWarmPrefixCache(
                        container: loaded,
                        systemPrompt: systemPrompt,
                        warmDecodeShader: true
                    )
                }

                try Task.checkCancellation()
                let loadMs = Int((ProcessInfo.processInfo.systemUptime - t0) * 1000)
                self.finishLoading(
                    container: loaded,
                    prefixCache: warmedPrefix,
                    preset: preset,
                    loadMs: loadMs
                )
            } catch is CancellationError {
                self.clearTaskIfMatching(preset: preset)
                throw CancellationError()
            } catch {
                self.failLoading(preset: preset, error: error)
                throw error
            }
        }

        loadingTask = task
    }

    /// Builds a reusable Prefix KV Cache for `systemPrompt`, optionally compiling the
    /// Metal decode shaders and pre-growing KV buffer capacity so the very first user
    /// dictation hits warm shaders with zero cache reallocation.
    private static func buildAndWarmPrefixCache(
        container: ModelContainer,
        systemPrompt: String,
        warmDecodeShader: Bool
    ) async throws -> PrefixCacheEntry {
        try await container.perform { context in
            let tokenizer = context.tokenizer
            let model = context.model

            let rawA = "SAYIT_PROBE_ALPHA"
            let rawB = "测试探针乙"
            let probeUserA = TextRefinerPrompt.userPrompt(rawTranscript: rawA)
            let probeUserB = TextRefinerPrompt.userPrompt(rawTranscript: rawB)
            let probeUserC = "SAYIT_PROBE_PLAIN"

            let tokensA = try tokenizer.applyChatTemplate(
                messages: [
                    ["role": "system", "content": systemPrompt],
                    ["role": "user", "content": probeUserA],
                ],
                tools: nil,
                additionalContext: ["enable_thinking": false]
            )
            let tokensB = try tokenizer.applyChatTemplate(
                messages: [
                    ["role": "system", "content": systemPrompt],
                    ["role": "user", "content": probeUserB],
                ],
                tools: nil,
                additionalContext: ["enable_thinking": false]
            )
            let tokensC = try tokenizer.applyChatTemplate(
                messages: [
                    ["role": "system", "content": systemPrompt],
                    ["role": "user", "content": probeUserC],
                ],
                tools: nil,
                additionalContext: ["enable_thinking": false]
            )

            // Assistant header = common suffix of `tokensA` and `tokensC`:
            // `<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n`
            var headerLen = 0
            let maxHeader = min(tokensA.count, tokensC.count)
            while headerLen < maxHeader &&
                  tokensA[tokensA.count - 1 - headerLen] == tokensC[tokensC.count - 1 - headerLen]
            {
                headerLen += 1
            }
            let assistantHeaderTokens = Array(tokensA[(tokensA.count - headerLen)...])

            // 1. Try caching all the way through `<transcript>\n` (saves 3 extra suffix tokens per call)
            var deepPrefixLen = 0
            let maxDeepPrefix = min(tokensA.count - headerLen, tokensB.count - headerLen)
            while deepPrefixLen < maxDeepPrefix && tokensA[deepPrefixLen] == tokensB[deepPrefixLen] {
                deepPrefixLen += 1
            }
            let deepPrefixTokens = Array(tokensA[0..<deepPrefixLen])
            let bodyA = tokenizer.encode(text: "\(rawA)\n</transcript>", addSpecialTokens: false)
            let bodyB = tokenizer.encode(text: "\(rawB)\n</transcript>", addSpecialTokens: false)

            let prefixTokens: [Int]
            let fastMode: FastTokenizeMode

            if !deepPrefixTokens.isEmpty &&
               (deepPrefixTokens + bodyA + assistantHeaderTokens == tokensA) &&
               (deepPrefixTokens + bodyB + assistantHeaderTokens == tokensB)
            {
                prefixTokens = deepPrefixTokens
                fastMode = .transcriptOpeningCached
            } else {
                // 2. Fall back to caching up to `<|im_start|>user\n`
                var userStartLen = 0
                let maxUserStart = min(tokensA.count - headerLen, tokensC.count - headerLen)
                while userStartLen < maxUserStart && tokensA[userStartLen] == tokensC[userStartLen] {
                    userStartLen += 1
                }
                let userStartPrefix = Array(tokensA[0..<userStartLen])
                let encodedUserA = tokenizer.encode(text: probeUserA, addSpecialTokens: false)
                prefixTokens = userStartPrefix
                if !userStartPrefix.isEmpty &&
                   (userStartPrefix + encodedUserA + assistantHeaderTokens == tokensA)
                {
                    fastMode = .userMessageStartCached
                } else {
                    fastMode = .templateFallback
                }
            }

            let cache = model.newCache(parameters: nil)
            // Use 512-token growth steps so prefix (~513) + suffix + output fit without mid-dictation reallocs
            for layerCache in cache {
                if let simple = layerCache as? KVCacheSimple {
                    simple.step = 512
                }
            }
            let isTrimmable = canTrimPromptCache(cache)

            if !prefixTokens.isEmpty {
                let stepSize = 512
                var offset = 0
                var state: LMOutput.State?
                while offset < prefixTokens.count {
                    let end = min(offset + stepSize, prefixTokens.count)
                    let chunk = Array(prefixTokens[offset..<end])
                    let out = model(
                        LMInput.Text(tokens: MLXArray(chunk).reshaped([1, chunk.count])),
                        cache: cache,
                        state: state
                    )
                    state = out.state
                    asyncEval(cache)
                    offset = end
                }
                eval(cache)

                // Compile 1-token decode Metal shaders during background startup warmup,
                // preserving the prefix snapshot cleanly for both trimmable and hybrid caches.
                if warmDecodeShader, let sampleToken = assistantHeaderTokens.first ?? prefixTokens.last {
                    let warmCache = isTrimmable ? cache : cache.map { $0.copy() }
                    let dummyOut = model(
                        LMInput.Text(tokens: MLXArray([sampleToken]).reshaped([1, 1])),
                        cache: warmCache,
                        state: state
                    )
                    let dummyTok = argMax(dummyOut.logits[0..., -1, 0...], axis: -1)
                    eval(dummyTok)
                    if isTrimmable {
                        trimPromptCache(cache, numTokens: 1)
                    }
                }
                Stream().synchronize()
            }

            return PrefixCacheEntry(
                systemPrompt: systemPrompt,
                prefixTokens: prefixTokens,
                assistantHeaderTokens: assistantHeaderTokens,
                fastMode: fastMode,
                isTrimmable: isTrimmable,
                cache: cache
            )
        }
    }

    private static func buildStopTokenIds(
        configuration: ModelConfiguration,
        tokenizer: any MLXLMCommon.Tokenizer
    ) -> Set<Int> {
        var stopTokenIds = configuration.eosTokenIds
        if let tokenizerEOS = tokenizer.eosTokenId {
            stopTokenIds.insert(tokenizerEOS)
        }
        for token in configuration.extraEOSTokens {
            if let id = tokenizer.convertTokenToId(token) {
                stopTokenIds.insert(id)
            }
        }
        if let unk = tokenizer.unknownTokenId {
            stopTokenIds.insert(unk)
        }
        return stopTokenIds
    }

    private func reportProgress(preset: RefinerModelPreset, progress: Double, message: String) {
        guard activePreset == preset else { return }
        setState(.loading(preset: preset, progress: progress, message: message))
    }

    private func finishLoading(
        container: ModelContainer,
        prefixCache: PrefixCacheEntry?,
        preset: RefinerModelPreset,
        loadMs: Int
    ) {
        loadingTask = nil
        guard activePreset == preset else {
            Memory.clearCache()
            return
        }
        self.container = container
        self.prefixCache = prefixCache
        self.loadedPreset = preset
        setState(.ready(preset: preset, loadMs: loadMs))
    }

    private func failLoading(preset: RefinerModelPreset, error: Error) {
        loadingTask = nil
        guard activePreset == preset else { return }
        setState(.failed(preset: preset, reason: error.localizedDescription))
    }

    private func clearTaskIfMatching(preset: RefinerModelPreset) {
        if activePreset == preset {
            loadingTask = nil
        }
    }

    /// Checks whether a local HuggingFace snapshot already exists on disk for offline reuse.
    public static func findExistingHuggingFaceSnapshot(modelId: String) -> URL? {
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
            guard fm.fileExists(atPath: config.path) else { continue }
            let contents = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            if contents.contains(where: { $0.pathExtension == "safetensors" }) {
                return dir
            }
        }
        return nil
    }
}

// MARK: - MLXLMCommon Bridges (Downloader & TokenizerLoader)

private struct RefinerHubDownloader: Downloader {
    let useHFMirror: Bool

    enum DownloadError: LocalizedError {
        case invalidRepoID(String)

        var errorDescription: String? {
            switch self {
            case .invalidRepoID(let id):
                return "无效的模型仓库 ID: \(id)"
            }
        }
    }

    func download(
        id: String,
        revision: String?,
        matching patterns: [String],
        useLatest: Bool,
        progressHandler: @Sendable @escaping (Progress) -> Void
    ) async throws -> URL {
        if !useLatest, let cached = MLXTextRefiner.findExistingHuggingFaceSnapshot(modelId: id) {
            let done = Progress(totalUnitCount: 1)
            done.completedUnitCount = 1
            progressHandler(done)
            return cached
        }

        guard let repoID = HuggingFace.Repo.ID(rawValue: id) else {
            throw DownloadError.invalidRepoID(id)
        }

        let host = useHFMirror ? URL(string: "https://hf-mirror.com")! : HubClient.defaultHost
        let client = HubClient(host: host)

        return try await client.downloadSnapshot(
            of: repoID,
            revision: revision ?? "main",
            matching: patterns,
            progressHandler: { @MainActor progress in
                progressHandler(progress)
            }
        )
    }
}

private struct RefinerTokenizerLoader: TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        let upstream = try await Tokenizers.AutoTokenizer.from(modelFolder: directory)
        return RefinerTokenizerBridge(upstream)
    }
}

private struct RefinerTokenizerBridge: MLXLMCommon.Tokenizer {
    private let upstream: any Tokenizers.Tokenizer

    init(_ upstream: any Tokenizers.Tokenizer) {
        self.upstream = upstream
    }

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        upstream.encode(text: text, addSpecialTokens: addSpecialTokens)
    }

    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        upstream.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens)
    }

    func convertTokenToId(_ token: String) -> Int? {
        upstream.convertTokenToId(token)
    }

    func convertIdToToken(_ id: Int) -> String? {
        upstream.convertIdToToken(id)
    }

    var bosToken: String? { upstream.bosToken }
    var eosToken: String? { upstream.eosToken }
    var unknownToken: String? { upstream.unknownToken }

    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        do {
            return try upstream.applyChatTemplate(
                messages: messages,
                tools: tools,
                additionalContext: additionalContext
            )
        } catch Tokenizers.TokenizerError.missingChatTemplate {
            throw MLXLMCommon.TokenizerError.missingChatTemplate
        }
    }
}
