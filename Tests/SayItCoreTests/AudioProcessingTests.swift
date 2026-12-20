import XCTest
@testable import SayItCore

final class AudioProcessingTests: XCTestCase {
    func testCompactAudioSilenceTrimsLeadingAndTrailing() {
        // 1s silence + 0.5s tone + 1s silence at 16kHz
        let silence = [Float](repeating: 0, count: 16_000)
        let tone = (0..<8_000).map { i in Float(0.3 * sin(2.0 * .pi * 440.0 * Double(i) / 16_000.0)) }
        let input = silence + tone + silence

        let compacted = AudioProcessing.compactAudioSilence(input)
        // Should keep 0.5s tone + ~0.25s head pad + ~0.25s tail pad = ~1.0s (16_000 samples)
        XCTAssertLessThan(compacted.count, input.count)
        XCTAssertGreaterThanOrEqual(compacted.count, tone.count)
    }

    func testCompactAudioSilenceCompressesLongInternalPause() {
        let tone = (0..<4_800).map { i in Float(0.25 * sin(2.0 * .pi * 440.0 * Double(i) / 16_000.0)) }
        let longPause = [Float](repeating: 0, count: 32_000) // 2.0s pause
        let input = tone + longPause + tone

        let compacted = AudioProcessing.compactAudioSilence(input)
        // Should be significantly shorter than original (2.0s pause -> ~0.35s)
        XCTAssertLessThan(compacted.count, input.count - 16_000)
    }

    func testChunkAudioLevelRespectsNoiseFloor() {
        let quiet = [Float](repeating: 0.001, count: 320)
        XCTAssertEqual(AudioProcessing.chunkAudioLevel(quiet), 0)

        let loud = (0..<320).map { i in Float(0.2 * sin(2.0 * .pi * 440.0 * Double(i) / 16_000.0)) }
        let level = AudioProcessing.chunkAudioLevel(loud)
        XCTAssertGreaterThan(level, 0.3)
        XCTAssertLessThanOrEqual(level, 1.0)
    }
}
