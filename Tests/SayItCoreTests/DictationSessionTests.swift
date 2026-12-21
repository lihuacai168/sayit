import XCTest
@testable import SayItCore

private final class MockRecorder: AudioRecorder, @unchecked Sendable {
    var deviceName: String = "Test Mic"
    var onChunk: (@Sendable ([Float]) -> Void)?
    var started = false
    var stopped = false

    func start(onChunk: @escaping @Sendable ([Float]) -> Void) throws {
        self.started = true
        self.onChunk = onChunk
    }

    func stop() throws {
        self.stopped = true
    }

    func emit(_ chunk: [Float]) {
        onChunk?(chunk)
    }
}

private final class MockTranscriber: ASRTranscriber, @unchecked Sendable {
    var resultText: String = "hello world"
    var lastRequest: TranscribeRequest?

    func transcribe(_ request: TranscribeRequest) async throws -> String {
        lastRequest = request
        return resultText
    }
}

private final class MockRefiner: TextRefiner, @unchecked Sendable {
    private let lock = NSLock()
    private var _lastRequest: RefineRequest?
    private var _callCount = 0
    var handler: @Sendable (RefineRequest) async throws -> String = { $0.rawTranscript }

    var lastRequest: RefineRequest? { lock.withLock { _lastRequest } }
    var callCount: Int { lock.withLock { _callCount } }

    func refine(_ request: RefineRequest) async throws -> String {
        lock.withLock {
            _lastRequest = request
            _callCount += 1
        }
        return try await handler(request)
    }
}

private final class MockInserter: TextInserter, @unchecked Sendable {
    var inserted: [(String, Bool)] = []
    func insert(_ text: String, restoreClipboard: Bool) {
        inserted.append((text, restoreClipboard))
    }
}

private final class MockFeedback: FeedbackSink, @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [SessionEvent] = []
    var events: [SessionEvent] { lock.withLock { _events } }
    func onSessionEvent(_ event: SessionEvent) {
        lock.withLock { _events.append(event) }
    }
}

private final class SessionTestClock: @unchecked Sendable {
    var now: Double
    init(_ now: Double) { self.now = now }
}

final class DictationSessionTests: XCTestCase {
    func testHappyPathDictationFlow() async throws {
        let suite = UserDefaults(suiteName: "sayit.test.\(UUID().uuidString)")!
        let settings = SettingsStore(defaults: suite)
        let dictURL = FileManager.default.temporaryDirectory.appendingPathComponent("empty-\(UUID().uuidString).json")
        let dict = UserDictionary(url: dictURL)
        let recorder = MockRecorder()
        let transcriber = MockTranscriber()
        let refiner = MockRefiner()
        let inserter = MockInserter()
        let feedback = MockFeedback()

        let clock = SessionTestClock(1.0)
        let session = DictationSession(
            settingsStore: settings,
            dictionary: dict,
            recorder: recorder,
            transcriber: transcriber,
            refiner: refiner,
            inserter: inserter,
            feedback: feedback,
            clock: { clock.now }
        )

        session.toggle()
        XCTAssertEqual(session.state, .recording)
        XCTAssertTrue(recorder.started)

        let chunk = (0..<8_000).map { i in Float(0.2 * sin(2.0 * .pi * 440.0 * Double(i) / 16_000.0)) }
        recorder.emit(chunk)
        clock.now += 1.0

        session.toggle()
        // Wait for async transcription task to finish
        for _ in 0..<50 {
            if session.state == .idle { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertEqual(session.state, .idle)
        XCTAssertTrue(recorder.stopped)
        XCTAssertEqual(refiner.callCount, 0)
        XCTAssertEqual(inserter.inserted.count, 1)
        XCTAssertEqual(inserter.inserted.first?.0, "hello world")
        XCTAssertTrue(feedback.events.contains(.recordingStarted))
        XCTAssertTrue(feedback.events.contains(.recordingStopped))
        XCTAssertTrue(feedback.events.contains(.transcribingStarted))
        XCTAssertFalse(feedback.events.contains(.refiningStarted))
    }

    func testRefinerEnabledFlowPassesHotwordsAndEmitsRefinedEvent() async throws {
        let suite = UserDefaults(suiteName: "sayit.test.\(UUID().uuidString)")!
        let settings = SettingsStore(defaults: suite)
        settings.update { $0.refinerPreset = .medium17B }

        let dictURL = FileManager.default.temporaryDirectory.appendingPathComponent("dict-\(UUID().uuidString).json")
        try """
        { "enabled": true, "hotwords": ["Claude", "MLX"] }
        """.write(to: dictURL, atomically: true, encoding: .utf8)
        let dict = UserDictionary(url: dictURL)

        let recorder = MockRecorder()
        let transcriber = MockTranscriber()
        transcriber.resultText = "嗯那个我们用克劳德和MLX来写"

        let refiner = MockRefiner()
        refiner.handler = { _ in "我们用 Claude 和 MLX 来写。" }

        let inserter = MockInserter()
        let feedback = MockFeedback()
        let clock = SessionTestClock(10.0)

        let session = DictationSession(
            settingsStore: settings,
            dictionary: dict,
            recorder: recorder,
            transcriber: transcriber,
            refiner: refiner,
            inserter: inserter,
            feedback: feedback,
            clock: { clock.now }
        )

        let chunk = (0..<8_000).map { i in Float(0.2 * sin(2.0 * .pi * 440.0 * Double(i) / 16_000.0)) }
        await session.runTranscription(frames: [chunk], duration: 1.0)

        XCTAssertEqual(session.state, .idle)
        XCTAssertEqual(refiner.callCount, 1)
        XCTAssertEqual(refiner.lastRequest?.hotwords, ["Claude", "MLX"])
        XCTAssertEqual(inserter.inserted.first?.0, "我们用 Claude 和 MLX 来写。")
        XCTAssertTrue(feedback.events.contains(.refiningStarted))

        let transcribedEvent = feedback.events.compactMap { event -> (String, String, Bool)? in
            if case .transcribed(let text, let rawText, let wasRefined, _, _) = event {
                return (text, rawText, wasRefined)
            }
            return nil
        }.first
        XCTAssertEqual(transcribedEvent?.0, "我们用 Claude 和 MLX 来写。")
        XCTAssertEqual(transcribedEvent?.1, "嗯那个我们用克劳德和MLX来写")
        XCTAssertEqual(transcribedEvent?.2, true)
    }

    func testRefinerFailureFallsBackSilentlyToRawTranscript() async throws {
        let suite = UserDefaults(suiteName: "sayit.test.\(UUID().uuidString)")!
        let settings = SettingsStore(defaults: suite)
        settings.update { $0.refinerPreset = .small06B }

        let dictURL = FileManager.default.temporaryDirectory.appendingPathComponent("empty-\(UUID().uuidString).json")
        let dict = UserDictionary(url: dictURL)
        let recorder = MockRecorder()
        let transcriber = MockTranscriber()
        transcriber.resultText = "嗯明天开会"

        struct Boom: Error {}
        let refiner = MockRefiner()
        refiner.handler = { _ in throw Boom() }

        let inserter = MockInserter()
        let feedback = MockFeedback()

        let session = DictationSession(
            settingsStore: settings,
            dictionary: dict,
            recorder: recorder,
            transcriber: transcriber,
            refiner: refiner,
            inserter: inserter,
            feedback: feedback
        )

        let chunk = (0..<8_000).map { i in Float(0.2 * sin(2.0 * .pi * 440.0 * Double(i) / 16_000.0)) }
        await session.runTranscription(frames: [chunk], duration: 1.0)

        XCTAssertEqual(inserter.inserted.first?.0, "嗯明天开会")
        let transcribedEvent = feedback.events.compactMap { event -> (String, String, Bool)? in
            if case .transcribed(let text, let rawText, let wasRefined, _, _) = event {
                return (text, rawText, wasRefined)
            }
            return nil
        }.first
        XCTAssertEqual(transcribedEvent?.0, "嗯明天开会")
        XCTAssertEqual(transcribedEvent?.1, "嗯明天开会")
        XCTAssertEqual(transcribedEvent?.2, false)
    }

    func testPureASRNormalizesChineseNumeralsWithTechUnits() async throws {
        let suite = UserDefaults(suiteName: "sayit.test.\(UUID().uuidString)")!
        let settings = SettingsStore(defaults: suite)
        // Refiner stays .off (pure ASR mode)
        let dictURL = FileManager.default.temporaryDirectory.appendingPathComponent("empty-\(UUID().uuidString).json")
        let dict = UserDictionary(url: dictURL)
        let recorder = MockRecorder()
        let transcriber = MockTranscriber()
        transcriber.resultText = "这个四B模型在十六GB内存上占二点三GB，多占一点内存"
        let refiner = MockRefiner()
        let inserter = MockInserter()
        let feedback = MockFeedback()

        let session = DictationSession(
            settingsStore: settings,
            dictionary: dict,
            recorder: recorder,
            transcriber: transcriber,
            refiner: refiner,
            inserter: inserter,
            feedback: feedback
        )

        let chunk = (0..<8_000).map { i in Float(0.2 * sin(2.0 * .pi * 440.0 * Double(i) / 16_000.0)) }
        await session.runTranscription(frames: [chunk], duration: 1.0)

        XCTAssertEqual(refiner.callCount, 0)
        XCTAssertEqual(inserter.inserted.first?.0, "这个4B模型在16GB内存上占2.3GB，多占一点内存")

        let transcribedEvent = feedback.events.compactMap { event -> (String, String, Bool)? in
            if case .transcribed(let text, let rawText, let wasRefined, _, _) = event {
                return (text, rawText, wasRefined)
            }
            return nil
        }.first
        XCTAssertEqual(transcribedEvent?.0, "这个4B模型在16GB内存上占2.3GB，多占一点内存")
        XCTAssertEqual(transcribedEvent?.1, "这个四B模型在十六GB内存上占二点三GB，多占一点内存")
        XCTAssertEqual(transcribedEvent?.2, false)
    }

    func testRefinerFallbackStillNormalizesNumericUnits() async throws {
        let suite = UserDefaults(suiteName: "sayit.test.\(UUID().uuidString)")!
        let settings = SettingsStore(defaults: suite)
        settings.update { $0.refinerPreset = .small06B }

        let dictURL = FileManager.default.temporaryDirectory.appendingPathComponent("empty-\(UUID().uuidString).json")
        let dict = UserDictionary(url: dictURL)
        let recorder = MockRecorder()
        let transcriber = MockTranscriber()
        transcriber.resultText = "我觉得四B够用了"

        struct Boom: Error {}
        let refiner = MockRefiner()
        refiner.handler = { _ in throw Boom() }

        let inserter = MockInserter()
        let feedback = MockFeedback()

        let session = DictationSession(
            settingsStore: settings,
            dictionary: dict,
            recorder: recorder,
            transcriber: transcriber,
            refiner: refiner,
            inserter: inserter,
            feedback: feedback
        )

        let chunk = (0..<8_000).map { i in Float(0.2 * sin(2.0 * .pi * 440.0 * Double(i) / 16_000.0)) }
        await session.runTranscription(frames: [chunk], duration: 1.0)

        XCTAssertEqual(inserter.inserted.first?.0, "我觉得4B够用了")
    }
}
