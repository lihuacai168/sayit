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
    private var loadedPreset: ASRModelPreset?
    private var tasksByPreset: [ASRModelPreset: Task<Void, Error>] = [:]
    private var lastProgressByPreset: [ASRModelPreset: (Double, String)] = [:]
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
        if model != nil, loadedPreset == activePreset { return }
        if tasksByPreset[activePreset] != nil { return }
        _ = startLoadingTask(preset: activePreset, useMirror: useHFMirror)
    }

    /// Switches to a different model preset without cancelling any in-flight download
    /// for the previous preset (the previous download continues in the background to disk cache).
    public func switchModel(to preset: ASRModelPreset, useMirror: Bool) {
        self.useHFMirror = useMirror
        if preset == activePreset, model != nil, loadedPreset == preset {
            return
        }

        activePreset = preset
        if loadedPreset != preset {
            model = nil
            loadedPreset = nil
        }

        // If this preset is already downloading in the background, re-attach UI to it
        if tasksByPreset[preset] != nil {
            let cached = lastProgressByPreset[preset] ?? (0.0, "正在继续下载 \(preset.displayName)...")
            setState(.loading(preset: preset, progress: cached.0, message: cached.1))
            return
        }

        _ = startLoadingTask(preset: preset, useMirror: useMirror)
    }

    /// Retries loading the current preset (e.g. after toggling mirror or fixing network).
    public func retryLoad(useMirror: Bool) {
        self.useHFMirror = useMirror
        let preset = activePreset
        tasksByPreset[preset]?.cancel()
        tasksByPreset[preset] = nil
        if loadedPreset == preset {
            model = nil
            loadedPreset = nil
        }
        _ = startLoadingTask(preset: preset, useMirror: useMirror)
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
        let target = activePreset
        if let model, loadedPreset == target { return model }
        if let task = tasksByPreset[target] {
            try await task.value
            if let model, loadedPreset == target { return model }
        }
        try await startLoadingTask(preset: target, useMirror: useHFMirror).value
        guard let model, loadedPreset == target else {
            throw NSError(
                domain: "SayIt.MLX",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "模型加载完成但实例不可用"]
            )
        }
        return model
    }

    private func startLoadingTask(preset: ASRModelPreset, useMirror: Bool) -> Task<Void, Error> {
        Self.applyMirrorEnvironment(useMirror)
        let initialMsg = "正在准备 \(preset.displayName)..."
        lastProgressByPreset[preset] = (0.0, initialMsg)
        if activePreset == preset {
            setState(.loading(preset: preset, progress: 0.0, message: initialMsg))
        }

        let task = Task<Void, Error>(priority: .userInitiated) {
            let localSnapshot = Self.findExistingHuggingFaceSnapshot(modelId: preset.rawValue)
            let monitorTask: Task<Void, Never>? = localSnapshot == nil ? Task.detached(priority: .utility) {
                let modelDir = Self.speechSwiftCacheDirectory(for: preset)
                let estMB = preset.estimatedSizeMB
                while !Task.isCancelled {
                    let bytes = Self.directorySizeBytes(at: modelDir)
                    if bytes > 0 {
                        let mb = Double(bytes) / (1024.0 * 1024.0)
                        let pct = min(0.78, (mb / estMB) * 0.78)
                        let msg = String(format: "正在下载权重... %.0f MB / ~%.0f MB", mb, estMB)
                        await self.reportProgress(preset: preset, progress: pct, message: msg)
                    }
                    try? await Task.sleep(for: .milliseconds(500))
                }
            } : nil

            defer { monitorTask?.cancel() }

            do {
                let t0 = ProcessInfo.processInfo.systemUptime
                let onProgress: @Sendable (Double, String) -> Void = { [weak self] progress, status in
                    if progress >= 0.80 || localSnapshot != nil {
                        monitorTask?.cancel()
                        Task.detached { [weak self] in
                            await self?.reportProgress(preset: preset, progress: progress, message: status)
                        }
                    }
                }

                let loaded = try await Qwen3ASRModel.fromPretrained(
                    modelId: preset.rawValue,
                    cacheDir: localSnapshot,
                    offlineMode: localSnapshot != nil,
                    progressHandler: onProgress
                )
                try Task.checkCancellation()
                let loadMs = Int((ProcessInfo.processInfo.systemUptime - t0) * 1000)
                self.finishLoading(model: loaded, preset: preset, loadMs: loadMs)
            } catch is CancellationError {
                self.clearTask(for: preset)
                throw CancellationError()
            } catch {
                self.failLoading(preset: preset, error: error)
                throw error
            }
        }

        tasksByPreset[preset] = task
        return task
    }

    private func reportProgress(preset: ASRModelPreset, progress: Double, message: String) {
        lastProgressByPreset[preset] = (progress, message)
        if activePreset == preset {
            setState(.loading(preset: preset, progress: progress, message: message))
        }
    }

    private func finishLoading(model: Qwen3ASRModel, preset: ASRModelPreset, loadMs: Int) {
        tasksByPreset[preset] = nil
        lastProgressByPreset[preset] = nil
        // Only keep the model in RAM if it is still the active preset;
        // otherwise weights remain cached on disk for instant future switching.
        guard activePreset == preset else { return }
        self.model = model
        self.loadedPreset = preset
        setState(.ready(preset: preset, loadMs: loadMs))
    }

    private func failLoading(preset: ASRModelPreset, error: Error) {
        tasksByPreset[preset] = nil
        lastProgressByPreset[preset] = nil
        guard activePreset == preset else { return }
        setState(.failed(preset: preset, reason: error.localizedDescription))
    }

    private func clearTask(for preset: ASRModelPreset) {
        tasksByPreset[preset] = nil
        lastProgressByPreset[preset] = nil
    }

    private static func applyMirrorEnvironment(_ enabled: Bool) {
        if enabled {
            setenv("HF_ENDPOINT", "https://hf-mirror.com", 1)
        } else {
            unsetenv("HF_ENDPOINT")
        }
    }

    /// Returns the default cache directory used by `speech-swift`'s HuggingFaceDownloader.
    private static func speechSwiftCacheDirectory(for preset: ASRModelPreset) -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/qwen3-speech/models")
            .appendingPathComponent(preset.rawValue)
    }

    /// Recursively sums file sizes under `url` (including `.incomplete/` downloads).
    private static func directorySizeBytes(at url: URL) -> UInt64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: []
        ) else {
            return 0
        }
        var total: UInt64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize
            else { continue }
            total += UInt64(max(0, size))
        }
        return total
    }

    /// Checks whether the model weights appear to already be cached locally on disk.
    public static func hasLocalCache(for preset: ASRModelPreset) -> Bool {
        if findExistingHuggingFaceSnapshot(modelId: preset.rawValue) != nil {
            return true
        }
        let fm = FileManager.default
        let speechDir = speechSwiftCacheDirectory(for: preset)
        if fm.fileExists(atPath: speechDir.appendingPathComponent("config.json").path),
           fm.fileExists(atPath: speechDir.appendingPathComponent("vocab.json").path)
        {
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
