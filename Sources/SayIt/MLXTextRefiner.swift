import Foundation
import HuggingFace
import MLX
import MLXLLM
import MLXLMCommon
import SayItCore
import Tokenizers

/// Actor-isolated in-process MLXLLM Text Refiner supporting Qwen3 4-bit presets
/// with thinking mode explicitly disabled (`enable_thinking: false`).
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

    private var activePreset: RefinerModelPreset
    private var useHFMirror: Bool
    private var container: ModelContainer?
    private var loadedPreset: RefinerModelPreset?
    private var loadingTask: Task<Void, Error>?
    private var state: LoadState
    private let onStateChange: (@Sendable (LoadState) -> Void)?

    public init(
        initialPreset: RefinerModelPreset = .off,
        useHFMirror: Bool = false,
        onStateChange: (@Sendable (LoadState) -> Void)? = nil
    ) {
        self.activePreset = initialPreset
        self.useHFMirror = useHFMirror
        self.state = initialPreset.isEnabled
            ? .loading(preset: initialPreset, progress: 0.0, message: "等待加载 \(initialPreset.shortName)...")
            : .disabled
        self.onStateChange = onStateChange
        Memory.cacheLimit = 512 * 1024 * 1024
    }

    public var currentState: LoadState { state }
    public var currentPreset: RefinerModelPreset { activePreset }

    private func setState(_ newState: LoadState) {
        state = newState
        onStateChange?(newState)
    }

    /// Preloads the active preset if enabled. Safe to call multiple times.
    public func preload() {
        guard activePreset.isEnabled else {
            setState(.disabled)
            return
        }
        if container != nil, loadedPreset == activePreset { return }
        if loadingTask != nil { return }
        startLoadingTask(preset: activePreset, useMirror: useHFMirror)
    }

    /// Switches to a new preset or disables refinement and releases model memory immediately.
    public func switchPreset(to preset: RefinerModelPreset, useMirror: Bool) {
        self.useHFMirror = useMirror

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
    public func retryLoad(useMirror: Bool) {
        self.useHFMirror = useMirror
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
        guard activePreset.isEnabled else {
            throw RefinerError.disabled
        }
        guard let container, loadedPreset == activePreset else {
            throw RefinerError.notReady
        }

        let systemPrompt = TextRefinerPrompt.systemPrompt(hotwords: request.hotwords)
        let userPrompt = TextRefinerPrompt.userPrompt(rawTranscript: request.rawTranscript)
        let maxTokens = TextRefinerGuardrail.computeMaxTokens(for: request.rawTranscript)

        let session = ChatSession(
            container,
            instructions: systemPrompt,
            generateParameters: GenerateParameters(
                maxTokens: maxTokens,
                temperature: 0.0
            ),
            additionalContext: ["enable_thinking": false]
        )
        return try await session.respond(to: userPrompt)
    }

    private func unloadModel() {
        container = nil
        loadedPreset = nil
        Memory.clearCache()
    }

    private func startLoadingTask(preset: RefinerModelPreset, useMirror: Bool) {
        let initialMsg = "正在准备精修模型 \(preset.shortName)..."
        setState(.loading(preset: preset, progress: 0.0, message: initialMsg))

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
                    let fraction = max(0.0, min(0.95, progress.fractionCompleted))
                    let msg: String
                    if fraction > 0.0 && fraction < 0.95 {
                        msg = String(format: "正在下载 %@... %.0f%%", preset.shortName, fraction * 100)
                    } else {
                        msg = "正在加载 \(preset.shortName)..."
                    }
                    Task.detached { [weak self] in
                        await self?.reportProgress(preset: preset, progress: fraction, message: msg)
                    }
                }

                try Task.checkCancellation()
                let loadMs = Int((ProcessInfo.processInfo.systemUptime - t0) * 1000)
                self.finishLoading(container: loaded, preset: preset, loadMs: loadMs)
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

    private func reportProgress(preset: RefinerModelPreset, progress: Double, message: String) {
        guard activePreset == preset else { return }
        setState(.loading(preset: preset, progress: progress, message: message))
    }

    private func finishLoading(container: ModelContainer, preset: RefinerModelPreset, loadMs: Int) {
        loadingTask = nil
        guard activePreset == preset else {
            Memory.clearCache()
            return
        }
        self.container = container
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
