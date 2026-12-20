import Foundation

public struct AppSettings: Sendable, Equatable {
    public var hotkey: String
    public var hotkey2: String
    public var language: String
    public var hudEnabled: Bool
    public var soundEnabled: Bool
    public var restoreClipboard: Bool

    public static let defaultHotkey = "left_ctrl+z"

    public init(
        hotkey: String = Self.defaultHotkey,
        hotkey2: String = "",
        language: String = "",
        hudEnabled: Bool = true,
        soundEnabled: Bool = true,
        restoreClipboard: Bool = true
    ) {
        self.hotkey = hotkey
        self.hotkey2 = hotkey2
        self.language = language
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
        let hudEnabled = defaults.object(forKey: Key.hudEnabled) as? Bool ?? true
        let soundEnabled = defaults.object(forKey: Key.soundEnabled) as? Bool ?? true
        let restoreClipboard = defaults.object(forKey: Key.restoreClipboard) as? Bool ?? true

        self.cached = AppSettings(
            hotkey: (hotkey?.isEmpty == false) ? hotkey! : AppSettings.defaultHotkey,
            hotkey2: hotkey2,
            language: language,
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
            defaults.set(cached.hudEnabled, forKey: Key.hudEnabled)
            defaults.set(cached.soundEnabled, forKey: Key.soundEnabled)
            defaults.set(cached.restoreClipboard, forKey: Key.restoreClipboard)
            return cached
        }
    }
}
