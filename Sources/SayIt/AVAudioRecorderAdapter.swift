@preconcurrency import AVFoundation
import CoreAudio
import Foundation
import SayItCore

/// Native AVAudioEngine microphone recorder that converts any hardware input format
/// into 16 kHz mono Float32 PCM chunks in real time.
final class AVAudioRecorderAdapter: AudioRecorder, @unchecked Sendable {
    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private var _deviceName: String = ""

    var deviceName: String {
        lock.withLock { _deviceName }
    }

    func start(onChunk: @escaping @Sendable ([Float]) -> Void) throws {
        try stop()

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            throw NSError(
                domain: "SayIt.Audio",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "未检测到可用麦克风输入设备"]
            )
        }

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(AudioProcessing.sampleRate),
            channels: AVAudioChannelCount(AudioProcessing.channels),
            interleaved: false
        ) else {
            throw NSError(
                domain: "SayIt.Audio",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "无法创建 16kHz 目标音频格式"]
            )
        }

        guard let converter = AVAudioConverter(from: hwFormat, to: targetFormat) else {
            throw NSError(
                domain: "SayIt.Audio",
                code: -3,
                userInfo: [NSLocalizedDescriptionKey: "无法初始化音频采样率转换器"]
            )
        }

        let ratio = targetFormat.sampleRate / hwFormat.sampleRate

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { buffer, _ in
            let outCapacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 16
            guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else {
                return
            }

            var error: NSError?
            var consumed = false
            let status = converter.convert(to: converted, error: &error) { _, outStatus in
                if consumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                outStatus.pointee = .haveData
                return buffer
            }

            guard status != .error, error == nil,
                  let channelData = converted.floatChannelData?[0],
                  converted.frameLength > 0
            else {
                return
            }

            let count = Int(converted.frameLength)
            let samples = Array(UnsafeBufferPointer(start: channelData, count: count))
            onChunk(samples)
        }

        engine.prepare()
        try engine.start()

        let name = Self.defaultInputDeviceName()
        lock.withLock {
            self.engine = engine
            self._deviceName = name
        }
    }

    func stop() throws {
        let activeEngine: AVAudioEngine? = lock.withLock {
            let current = self.engine
            self.engine = nil
            return current
        }
        if let activeEngine {
            activeEngine.inputNode.removeTap(onBus: 0)
            activeEngine.stop()
        }
    }

    private static func defaultInputDeviceName() -> String {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        ) == noErr else {
            return ""
        }

        var cfName: Unmanaged<CFString>?
        var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var nameAddress = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(
            deviceID,
            &nameAddress,
            0,
            nil,
            &nameSize,
            &cfName
        ) == noErr,
        let name = cfName?.takeRetainedValue() as String?
        else {
            return ""
        }
        return name
    }
}
