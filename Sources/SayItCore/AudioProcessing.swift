import Foundation

/// Pure audio signal processing: silence compaction and perceptual loudness metering.
/// Operates directly on 16 kHz mono Float32 samples in [-1.0, 1.0].
public enum AudioProcessing {
    public static let sampleRate: Int = 16_000
    public static let channels: Int = 1

    /// Conservatively trims leading/trailing silence and compresses internal pauses
    /// longer than `maxPauseMs` down to `keepPauseMs`.
    public static func compactAudioSilence(
        _ samples: [Float],
        sampleRate: Int = Self.sampleRate,
        padMs: Int = 250,
        maxPauseMs: Int = 700,
        keepPauseMs: Int = 350
    ) -> [Float] {
        let win = Int(Double(sampleRate) * 0.02) // 20 ms frame (320 samples at 16 kHz)
        guard win > 0 else { return samples }
        let frameCount = samples.count / win
        guard frameCount >= 5 else { return samples }

        var rmsValues = [Float](repeating: 0, count: frameCount)
        var peak: Float = 0
        for f in 0..<frameCount {
            let start = f * win
            var sumSq: Float = 0
            for j in start..<(start + win) {
                let s = samples[j]
                sumSq += s * s
            }
            let rms = sqrt(sumSq / Float(win))
            rmsValues[f] = rms
            if rms > peak { peak = rms }
        }

        // Equivalent to int16 threshold: max(120, min(260, peak * 0.02)) / 32768
        let minPeak: Float = 1.0 / 32768.0
        guard peak > minPeak else { return samples }
        let lowFloor: Float = 120.0 / 32768.0
        let highCeil: Float = 260.0 / 32768.0
        let threshold = max(lowFloor, min(highCeil, peak * 0.02))

        var firstVoiced = -1
        var lastVoiced = -1
        var voiced = [Bool](repeating: false, count: frameCount)
        for f in 0..<frameCount {
            if rmsValues[f] > threshold {
                voiced[f] = true
                if firstVoiced == -1 { firstVoiced = f }
                lastVoiced = f
            }
        }
        guard firstVoiced != -1 else { return samples }

        let padFrames = max(1, padMs / 20)
        let startF = max(0, firstVoiced - padFrames)
        let endF = min(frameCount, lastVoiced + 1 + padFrames)

        let maxPauseF = max(1, maxPauseMs / 20)
        let keepHeadF = max(1, Int(Double(keepPauseMs) * 0.55) / 20)
        let keepTailF = max(1, Int(Double(keepPauseMs) * 0.45) / 20)

        var output: [Float] = []
        output.reserveCapacity((endF - startF) * win)

        var i = startF
        while i < endF {
            if voiced[i] {
                var j = i
                while j < endF && voiced[j] { j += 1 }
                output.append(contentsOf: samples[(i * win)..<(j * win)])
                i = j
            } else {
                var j = i
                while j < endF && !voiced[j] { j += 1 }
                let run = j - i
                if run > maxPauseF {
                    output.append(contentsOf: samples[(i * win)..<((i + keepHeadF) * win)])
                    output.append(contentsOf: samples[((j - keepTailF) * win)..<(j * win)])
                } else {
                    output.append(contentsOf: samples[(i * win)..<(j * win)])
                }
                i = j
            }
        }

        return output.isEmpty ? samples : output
    }

    /// Maps a Float32 PCM chunk to a perceptual 0.0...1.0 loudness level for HUD metering.
    public static func chunkAudioLevel(_ chunk: [Float]) -> Float {
        guard !chunk.isEmpty else { return 0 }
        var sumSq: Float = 0
        for s in chunk { sumSq += s * s }
        let rms = sqrt(sumSq / Float(chunk.count))
        let noiseFloor: Float = 260.0 / 32768.0
        guard rms >= noiseFloor else { return 0 }
        let db = 20.0 * log10(rms)
        // Map [-42 dBFS, -12 dBFS] with a mild curve so ambient room noise stays flat
        let norm = max(0.0, min(1.0, (db + 42.0) / 30.0))
        return pow(norm, 1.3)
    }

    /// Returns the maximum absolute sample amplitude (0.0...1.0) across recorded chunks.
    public static func audioPeakLevel(_ chunks: [[Float]]) -> Float {
        var peak: Float = 0
        for chunk in chunks {
            for s in chunk {
                let a = abs(s)
                if a > peak { peak = a }
            }
        }
        return peak
    }
}
