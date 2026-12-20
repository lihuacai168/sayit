import Foundation
@preconcurrency import Qwen3ASR
import SayItCore

/// Actor-isolated in-process MLX GPU transcriber supporting Qwen3-ASR 1.7B-8bit and 0.6B-4bit.
public actor MLXTranscriber: ASRTranscriber {
    public enum LoadState: Sendable, Equatable {
        case idle(preset: ASRModelPreset)
        case loading(preset: ASRModelPreset, progress: Double, message: String)
        case ready(preset: ASRModelPreset, loadMs: Int)
        case failed(preset: ASRModelPreset, reason: String)

        public var isReady: Bool {
            if case .ready = self { return true }
            return false
        }

        public var preset: ASRModelPreset {
            switch self {
            case .idle(let p), .loading(let p, _, _), .ready(let p, _), .failed(let p, _):
                return p
            }
        }
    }

    private var activePreset: ASRModelPreset
    private var useHFMirror: Bool
    private var model: Qwen3ASRModel?
    private var loadingTask: Task<Void, Error>?
    private var generation: Int = 0
    private var state: LoadState
    private let onStateChange: (@Sendable (LoadState) -> Void)?

    public init(
        initialPreset: ASRModelPreset = .large17B,
        useHFMirror: Bool = false,
        onStateChange: (@Sendable (LoadState) -> Void)? = nil
    ) {
        self.activePreset = initialPreset
        self.useHFMirror = useHFMirror
        self.state = .idle(preset: initialPreset)
        self.onStateChange = onStateChange
    }

    public var currentState: LoadState { state }
    public var currentPreset: ASRModelPreset { activePreset }

    private func setState(_ newState: LoadState) {
        state = newState
        onStateChange?(newState)
    }

    /// Preloads the active model weights in the background. Safe to call multiple times.
    public func preload() {
        guard model == nil, loadingTask == nil else { return }
        _ = startLoadingTask(preset: activePreset, useMirror: useHFMirror)
    }

    /// Switches to a different model preset, unloading the previous model first to free RAM.
    public func switchModel(to preset: ASRModelPreset, useMirror: Bool) {
        self.useHFMirror = useMirror
        if preset == activePreset, model != nil {
            return
        }
        if preset == activePreset, loadingTask != nil {
            return
        }
        loadingTask?.cancel()
        loadingTask = nil
        model = nil
        activePreset = preset
        _ = startLoadingTask(preset: preset, useMirror: useMirror)
    }

    /// Retries loading the current preset (e.g. after toggling mirror or fixing network).
    public func retryLoad(useMirror: Bool) {
        self.useHFMirror = useMirror
        loadingTask?.cancel()
        loadingTask = nil
        model = nil
        _ = startLoadingTask(preset: activePreset, useMirror: useMirror)
    }

    public func setUseHFMirror(_ enabled: Bool) {
        self.useHFMirror = enabled
        Self.applyMirrorEnvironment(enabled)
    }

    public func transcribe(_ request: TranscribeRequest) async throws -> String {
        let loaded = try await ensureModelLoaded()
        let options = Qwen3DecodingOptions(
            language: request.language,
            context: request.hotwords
        )
        return try loaded.transcribeThrowing(
            audio: request.samples,
            sampleRate: request.sampleRate,
            options: options
        )
    }

    private func ensureModelLoaded() async throws -> Qwen3ASRModel {
        if let model { return model }
        if let task = loadingTask {
            try await task.value
            if let model { return model }
        }
        try await startLoadingTask(preset: activePreset, useMirror: useHFMirror).value
        guard let model else {
            throw NSError(
                domain: "SayIt.MLX",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "模型加载完成但实例不可用"]
            )
        }
        return model
    }

    private func startLoadingTask(preset: ASRModelPreset, useMirror: Bool) -> Task<Void, Error> {
        generation += 1
        let expectedGen = generation
        let stateHandler = onStateChange
        Self.applyMirrorEnvironment(useMirror)
        setState(.loading(preset: preset, progress: 0.0, message: "正在准备 \(preset.displayName)..."))

        let task = Task<Void, Error>(priority: .userInitiated) {
            do {
                let t0 = ProcessInfo.processInfo.systemUptime
                let localSnapshot = Self.findExistingHuggingFaceSnapshot(modelId: preset.rawValue)

                let loaded = try await Qwen3ASRModel.fromPretrained(
                    modelId: preset.rawValue,
                    cacheDir: localSnapshot,
                    offlineMode: localSnapshot != nil,
                    progressHandler: { progress, status in
                        stateHandler?(.loading(preset: preset, progress: progress, message: status))
                    }
                )
                try Task.checkCancellation()
                let loadMs = Int((ProcessInfo.processInfo.systemUptime - t0) * 1000)
                self.finishLoading(model: loaded, preset: preset, loadMs: loadMs, generation: expectedGen)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                self.failLoading(preset: preset, error: error, generation: expectedGen)
                throw error
            }
        }

        loadingTask = task
        return task
    }

    private func finishLoading(model: Qwen3ASRModel, preset: ASRModelPreset, loadMs: Int, generation: Int) {
        guard generation == self.generation else { return }
        self.model = model
        self.loadingTask = nil
        setState(.ready(preset: preset, loadMs: loadMs))
    }

    private func failLoading(preset: ASRModelPreset, error: Error, generation: Int) {
        guard generation == self.generation else { return }
        self.loadingTask = nil
        setState(.failed(preset: preset, reason: error.localizedDescription))
    }

    private static func applyMirrorEnvironment(_ enabled: Bool) {
        if enabled {
            setenv("HF_ENDPOINT", "https://hf-mirror.com", 1)
        } else {
            unsetenv("HF_ENDPOINT")
        }
    }

    /// Checks whether the model weights appear to already be cached locally on disk.
    public static func hasLocalCache(for preset: ASRModelPreset) -> Bool {
        if findExistingHuggingFaceSnapshot(modelId: preset.rawValue) != nil {
            return true
        }
        let fm = FileManager.default
        let sanitized = preset.rawValue.replacingOccurrences(of: "/", with: "_")
        let candidates = [
            fm.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Caches/huggingface/hub/models--" + preset.rawValue.replacingOccurrences(of: "/", with: "--")),
            fm.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Caches/qwen3-speech")
                .appendingPathComponent(sanitized),
            fm.homeDirectoryForCurrentUser
                .appendingPathComponent(".cache/qwen3-speech")
                .appendingPathComponent(sanitized),
        ]
        for dir in candidates where fm.fileExists(atPath: dir.appendingPathComponent("config.json").path) {
            return true
        }
        return false
    }

    /// Reuses an already-downloaded Python HuggingFace hub snapshot if present so
    /// existing users don't download weights twice.
    private static func findExistingHuggingFaceSnapshot(modelId: String) -> URL? {
        let fm = FileManager.default
        let sanitized = "models--" + modelId.replacingOccurrences(of: "/", with: "--")
        let snapshotsRoot = fm.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/huggingface/hub")
            .appendingPathComponent(sanitized)
            .appendingPathComponent("snapshots")

        guard let entries = try? fm.contentsOfDirectory(
            at: snapshotsRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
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
