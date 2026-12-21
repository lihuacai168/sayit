import Foundation

public enum ASRModelPreset: String, CaseIterable, Sendable, Equatable, Identifiable {
    case large17B = "mlx-community/Qwen3-ASR-1.7B-8bit"
    case large17B4Bit = "mlx-community/Qwen3-ASR-1.7B-4bit"
    case small06B = "aufklarer/Qwen3-ASR-0.6B-MLX-4bit"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .large17B: return "Qwen3-ASR 1.7B (8-bit 高精度)"
        case .large17B4Bit: return "Qwen3-ASR 1.7B (4-bit 均衡)"
        case .small06B: return "Qwen3-ASR 0.6B (轻量极速)"
        }
    }

    public var shortName: String {
        switch self {
        case .large17B: return "1.7B (8-bit)"
        case .large17B4Bit: return "1.7B (4-bit)"
        case .small06B: return "0.6B"
        }
    }

    public var sizeHint: String {
        switch self {
        case .large17B: return "约 2.3 GB · 8-bit · 推荐 16GB+ 内存"
        case .large17B4Bit: return "约 1.5 GB · 4-bit · 省内存推荐"
        case .small06B: return "约 700 MB · 4-bit · 适合 8GB/16GB 内存"
        }
    }

    public var estimatedSizeMB: Double {
        switch self {
        case .large17B: return 2350.0
        case .large17B4Bit: return 1535.0
        case .small06B: return 700.0
        }
    }
}

public struct AppSettings: Sendable, Equatable {
    public var hotkey: String
    public var hotkey2: String
    public var language: String
    public var modelPreset: ASRModelPreset
    public var refinerPreset: RefinerModelPreset
    public var useHFMirror: Bool
    public var hudEnabled: Bool
    public var soundEnabled: Bool
    public var restoreClipboard: Bool

    public static let defaultHotkey = "left_ctrl+z"

    public init(
        hotkey: String = Self.defaultHotkey,
        hotkey2: String = "",
        language: String = "",
        modelPreset: ASRModelPreset = .large17B,
        refinerPreset: RefinerModelPreset = .off,
        useHFMirror: Bool = false,
        hudEnabled: Bool = true,
        soundEnabled: Bool = true,
        restoreClipboard: Bool = true
    ) {
        self.hotkey = hotkey
        self.hotkey2 = hotkey2
        self.language = language
        self.modelPreset = modelPreset
        self.refinerPreset = refinerPreset
        self.useHFMirror = useHFMirror
        self.hudEnabled = hudEnabled
        self.soundEnabled = soundEnabled
        self.restoreClipboard = restoreClipboard
    }
}

/// Persisted user preferences backed by UserDefaults.
public final class SettingsStore: @unchecked Sendable {
    private enum Key {
        static let hotkey = "sayit.hotkey"
        static let hotkey2 = "sayit.hotkey2"
        static let language = "sayit.language"
        static let modelPreset = "sayit.modelPreset"
        static let refinerPreset = "sayit.refinerPreset"
        static let useHFMirror = "sayit.useHFMirror"
        static let hudEnabled = "sayit.hudEnabled"
        static let soundEnabled = "sayit.soundEnabled"
        static let restoreClipboard = "sayit.restoreClipboard"
    }

    private let defaults: UserDefaults
    private let lock = NSLock()
    private var cached: AppSettings

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let hotkey = defaults.string(forKey: Key.hotkey)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hotkey2 = defaults.string(forKey: Key.hotkey2)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let language = defaults.string(forKey: Key.language)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawModel = defaults.string(forKey: Key.modelPreset) ?? ""
        let modelPreset = ASRModelPreset(rawValue: rawModel) ?? .large17B
        let rawRefiner = defaults.string(forKey: Key.refinerPreset) ?? ""
        let refinerPreset = RefinerModelPreset.fromStoredRawValue(rawRefiner)
        let useHFMirror = defaults.object(forKey: Key.useHFMirror) as? Bool ?? false
        let hudEnabled = defaults.object(forKey: Key.hudEnabled) as? Bool ?? true
        let soundEnabled = defaults.object(forKey: Key.soundEnabled) as? Bool ?? true
        let restoreClipboard = defaults.object(forKey: Key.restoreClipboard) as? Bool ?? true

        self.cached = AppSettings(
            hotkey: (hotkey?.isEmpty == false) ? hotkey! : AppSettings.defaultHotkey,
            hotkey2: hotkey2,
            language: language,
            modelPreset: modelPreset,
            refinerPreset: refinerPreset,
            useHFMirror: useHFMirror,
            hudEnabled: hudEnabled,
            soundEnabled: soundEnabled,
            restoreClipboard: restoreClipboard
        )
    }

    public var current: AppSettings {
        lock.withLock { cached }
    }

    @discardableResult
    public func update(_ mutate: (inout AppSettings) -> Void) -> AppSettings {
        lock.withLock {
            mutate(&cached)
            defaults.set(cached.hotkey, forKey: Key.hotkey)
            defaults.set(cached.hotkey2, forKey: Key.hotkey2)
            defaults.set(cached.language, forKey: Key.language)
            defaults.set(cached.modelPreset.rawValue, forKey: Key.modelPreset)
            defaults.set(cached.refinerPreset.rawValue, forKey: Key.refinerPreset)
            defaults.set(cached.useHFMirror, forKey: Key.useHFMirror)
            defaults.set(cached.hudEnabled, forKey: Key.hudEnabled)
            defaults.set(cached.soundEnabled, forKey: Key.soundEnabled)
            defaults.set(cached.restoreClipboard, forKey: Key.restoreClipboard)
            return cached
        }
    }
}
