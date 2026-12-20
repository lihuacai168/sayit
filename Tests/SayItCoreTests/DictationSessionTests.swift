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
        let inserter = MockInserter()
        let feedback = MockFeedback()

        let clock = SessionTestClock(1.0)
        let session = DictationSession(
            settingsStore: settings,
            dictionary: dict,
            recorder: recorder,
            transcriber: transcriber,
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
        XCTAssertEqual(inserter.inserted.count, 1)
        XCTAssertEqual(inserter.inserted.first?.0, "hello world")
        XCTAssertTrue(feedback.events.contains(.recordingStarted))
        XCTAssertTrue(feedback.events.contains(.recordingStopped))
        XCTAssertTrue(feedback.events.contains(.transcribingStarted))
    }
}
