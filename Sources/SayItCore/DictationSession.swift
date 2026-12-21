import Foundation

public enum SessionState: String, Sendable, Equatable {
    case idle
    case recording
    case transcribing
    case refining
}

public enum SessionEvent: Sendable, Equatable {
    case recordingStarted
    case recordingStopped
    case recordingTooShort(durationSecs: Double)
    case transcribingStarted
    case refiningStarted
    case emptyResult(durationSecs: Double, elapsedSecs: Double, peakLevel: Float, deviceName: String)
    case transcribed(text: String, rawText: String, wasRefined: Bool, durationSecs: Double, elapsedSecs: Double)
    case failed(reason: String)
}

public struct TranscribeRequest: Sendable {
    public let samples: [Float]
    public let sampleRate: Int
    public let language: String?
    public let hotwords: String?

    public init(samples: [Float], sampleRate: Int = AudioProcessing.sampleRate, language: String? = nil, hotwords: String? = nil) {
        self.samples = samples
        self.sampleRate = sampleRate
        self.language = language
        self.hotwords = hotwords
    }
}

public protocol AudioRecorder: Sendable {
    var deviceName: String { get }
    func start(onChunk: @escaping @Sendable ([Float]) -> Void) throws
    func stop() throws
}

public protocol ASRTranscriber: Sendable {
    func transcribe(_ request: TranscribeRequest) async throws -> String
}

public protocol TextInserter: Sendable {
    func insert(_ text: String, restoreClipboard: Bool)
}

public protocol FeedbackSink: Sendable {
    func onSessionEvent(_ event: SessionEvent)
}

/// Core idle -> recording -> transcribing -> (refining ->) idle state machine.
public final class DictationSession: @unchecked Sendable {
    public static let defaultMinDurationSecs: Double = 0.25

    private let settingsStore: SettingsStore
    private let dictionary: UserDictionary
    private let recorder: AudioRecorder
    private let transcriber: ASRTranscriber
    private let refiner: (any TextRefiner)?
    private let inserter: TextInserter
    private let feedback: FeedbackSink
    private let clock: @Sendable () -> Double
    private let minDurationSecs: Double
    private let refineTimeoutSecs: Double

    private let lock = NSLock()
    private var _state: SessionState = .idle
    private var frames: [[Float]] = []
    private var startedAt: Double = 0
    private var _audioLevel: Float = 0

    public init(
        settingsStore: SettingsStore,
        dictionary: UserDictionary,
        recorder: AudioRecorder,
        transcriber: ASRTranscriber,
        refiner: (any TextRefiner)? = nil,
        inserter: TextInserter,
        feedback: FeedbackSink,
        clock: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime },
        minDurationSecs: Double = defaultMinDurationSecs,
        refineTimeoutSecs: Double = TextRefinerGuardrail.defaultTimeoutSecs
    ) {
        self.settingsStore = settingsStore
        self.dictionary = dictionary
        self.recorder = recorder
        self.transcriber = transcriber
        self.refiner = refiner
        self.inserter = inserter
        self.feedback = feedback
        self.clock = clock
        self.minDurationSecs = minDurationSecs
        self.refineTimeoutSecs = refineTimeoutSecs
    }

    public var state: SessionState {
        lock.withLock { _state }
    }

    public var isActive: Bool {
        lock.withLock { _state != .idle }
    }

    public var audioLevel: Float {
        lock.withLock { _audioLevel }
    }

    private func onAudioChunk(_ chunk: [Float]) {
        let level = AudioProcessing.chunkAudioLevel(chunk)
        lock.withLock {
            if _state == .recording {
                frames.append(chunk)
                _audioLevel = max(level, _audioLevel * 0.65)
            }
        }
    }

    public func toggle() {
        enum Transition {
            case ignore
            case start
            case stopShort(duration: Double)
            case stopTranscribe(frames: [[Float]], duration: Double)
        }

        let transition: Transition = lock.withLock {
            switch _state {
            case .transcribing, .refining:
                return .ignore
            case .idle:
                frames = []
                _audioLevel = 0
                _state = .recording
                startedAt = clock()
                return .start
            case .recording:
                let duration = clock() - startedAt
                let captured = frames
                frames = []
                _audioLevel = 0
                if duration >= minDurationSecs && !captured.isEmpty {
                    _state = .transcribing
                    return .stopTranscribe(frames: captured, duration: duration)
                } else {
                    _state = .idle
                    return .stopShort(duration: duration)
                }
            }
        }

        switch transition {
        case .ignore:
            return
        case .start:
            do {
                try recorder.start { [weak self] chunk in
                    self?.onAudioChunk(chunk)
                }
                feedback.onSessionEvent(.recordingStarted)
            } catch {
                lock.withLock {
                    _state = .idle
                    frames = []
                }
                feedback.onSessionEvent(.failed(reason: "无法启动录音: \(error.localizedDescription)"))
            }
        case .stopShort(let duration):
            do {
                try recorder.stop()
            } catch {
                feedback.onSessionEvent(.failed(reason: "停止录音失败: \(error.localizedDescription)"))
                return
            }
            feedback.onSessionEvent(.recordingStopped)
            feedback.onSessionEvent(.recordingTooShort(durationSecs: duration))
        case .stopTranscribe(let captured, let duration):
            do {
                try recorder.stop()
            } catch {
                lock.withLock { _state = .idle }
                feedback.onSessionEvent(.failed(reason: "停止录音失败: \(error.localizedDescription)"))
                return
            }
            feedback.onSessionEvent(.recordingStopped)
            let deviceName = recorder.deviceName
            feedback.onSessionEvent(.transcribingStarted)

            Task.detached(priority: .userInitiated) { [weak self] in
                await self?.runTranscription(frames: captured, duration: duration, deviceName: deviceName)
            }
        }
    }

    public func runTranscription(frames: [[Float]], duration: Double, deviceName: String = "") async {
        defer {
            lock.withLock { _state = .idle }
        }
        do {
            let peak = AudioProcessing.audioPeakLevel(frames)
            let merged = frames.flatMap { $0 }
            let compacted = AudioProcessing.compactAudioSilence(merged)
            let settings = settingsStore.current
            let lang = settings.language.isEmpty ? nil : settings.language
            let hotwords = dictionary.hotwordsList(limit: TextRefinerPrompt.maxHotwords)
            let hw = hotwords.joined(separator: ", ")
            let request = TranscribeRequest(
                samples: compacted,
                sampleRate: AudioProcessing.sampleRate,
                language: lang,
                hotwords: hw.isEmpty ? nil : hw
            )

            let t0 = clock()
            let rawText = try await transcriber.transcribe(request)
                .trimmingCharacters(in: .whitespacesAndNewlines)

            guard !rawText.isEmpty else {
                let elapsed = clock() - t0
                feedback.onSessionEvent(.emptyResult(
                    durationSecs: duration,
                    elapsedSecs: elapsed,
                    peakLevel: peak,
                    deviceName: deviceName
                ))
                return
            }

            let finalText: String
            let wasRefined: Bool
            if settings.refinerPreset.isEnabled, let refiner {
                lock.withLock { _state = .refining }
                feedback.onSessionEvent(.refiningStarted)
                let outcome = await TextRefinerGuardrail.runWithFallback(
                    rawTranscript: rawText,
                    language: lang,
                    hotwords: hotwords,
                    refiner: refiner,
                    timeoutSecs: refineTimeoutSecs
                )
                finalText = outcome.wasRefined
                    ? outcome.text
                    : TextRefinerGuardrail.normalizeNumericUnits(outcome.text)
                wasRefined = outcome.wasRefined
            } else {
                finalText = TextRefinerGuardrail.normalizeNumericUnits(rawText)
                wasRefined = false
            }

            let elapsed = clock() - t0
            inserter.insert(finalText, restoreClipboard: settings.restoreClipboard)
            feedback.onSessionEvent(.transcribed(
                text: finalText,
                rawText: rawText,
                wasRefined: wasRefined,
                durationSecs: duration,
                elapsedSecs: elapsed
            ))
        } catch {
            feedback.onSessionEvent(.failed(reason: error.localizedDescription))
        }
    }

    public func close() {
        let wasRecording = lock.withLock {
            let was = (_state == .recording)
            _state = .idle
            frames = []
            _audioLevel = 0
            return was
        }
        if wasRecording {
            try? recorder.stop()
        }
    }
}
