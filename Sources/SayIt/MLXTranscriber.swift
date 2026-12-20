import Foundation
import Qwen3ASR
import SayItCore

/// Actor-isolated in-process MLX GPU transcriber fixed to Qwen3-ASR-1.7B-8bit.
public actor MLXTranscriber: ASRTranscriber {
    public static let modelId = "mlx-community/Qwen3-ASR-1.7B-8bit"
    public static let displayName = "Qwen3-ASR 1.7B (MLX)"

    public enum LoadState: Sendable, Equatable {
        case idle
        case loading(progress: Double, message: String)
        case ready(loadMs: Int)
        case failed(String)
    }

    private var model: Qwen3ASRModel?
    private var loadingTask: Task<Void, Error>?
    private var state: LoadState = .idle
    private let onStateChange: (@Sendable (LoadState) -> Void)?

    public init(onStateChange: (@Sendable (LoadState) -> Void)? = nil) {
        self.onStateChange = onStateChange
    }

    public var currentState: LoadState { state }

    private func setState(_ newState: LoadState) {
        state = newState
        onStateChange?(newState)
    }

    /// Preloads the 1.7B-8bit MLX weights in the background. Safe to call multiple times.
    public func preload() {
        guard model == nil, loadingTask == nil else { return }
        _ = startLoadingTask()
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
        try await startLoadingTask().value
        guard let model else {
            throw NSError(
                domain: "SayIt.MLX",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "模型加载完成但实例不可用"]
            )
        }
        return model
    }

    private func startLoadingTask() -> Task<Void, Error> {
        let stateHandler = onStateChange
        setState(.loading(progress: 0.0, message: "正在加载 Qwen3-ASR 1.7B..."))

        let task = Task<Void, Error>(priority: .userInitiated) {
            do {
                let t0 = ProcessInfo.processInfo.systemUptime
                let localSnapshot = Self.findExistingHuggingFaceSnapshot(modelId: Self.modelId)

                let loaded = try await Qwen3ASRModel.fromPretrained(
                    modelId: Self.modelId,
                    cacheDir: localSnapshot,
                    offlineMode: localSnapshot != nil,
                    progressHandler: { progress, status in
                        stateHandler?(.loading(progress: progress, message: status))
                    }
                )
                let loadMs = Int((ProcessInfo.processInfo.systemUptime - t0) * 1000)
                self.finishLoading(model: loaded, loadMs: loadMs)
            } catch {
                self.failLoading(error: error)
                throw error
            }
        }

        loadingTask = task
        return task
    }

    private func finishLoading(model: Qwen3ASRModel, loadMs: Int) {
        self.model = model
        self.loadingTask = nil
        setState(.ready(loadMs: loadMs))
    }

    private func failLoading(error: Error) {
        self.loadingTask = nil
        setState(.failed(error.localizedDescription))
    }

    /// Reuses an already-downloaded Python HuggingFace hub snapshot if present so
    /// existing users don't download 1.7 GB twice.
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
