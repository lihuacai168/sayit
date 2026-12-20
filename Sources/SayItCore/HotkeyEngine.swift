import Foundation

/// Platform-agnostic key press or release event.
public struct KeyEvent: Sendable, Equatable {
    public let name: String?
    public let char: String?
    public let vk: Int?

    public init(name: String? = nil, char: String? = nil, vk: Int? = nil) {
        self.name = name
        self.char = char
        self.vk = vk
    }
}

public struct HotkeySpec: Sendable, Equatable {
    public let raw: String
    public let requiredMods: Set<String>
    public let trigger: String

    public init(raw: String, requiredMods: Set<String>, trigger: String) {
        self.raw = raw
        self.requiredMods = requiredMods
        self.trigger = trigger
    }
}

public enum HotkeyParseError: Error, LocalizedError, Equatable, Sendable {
    case empty
    case unsupportedSingleKey(String)
    case unsupportedModifier(String)
    case unsupportedTrigger(String)

    public var errorDescription: String? {
        switch self {
        case .empty:
            return "快捷键不能为空"
        case .unsupportedSingleKey(let name):
            return "不支持的单键: \(name)"
        case .unsupportedModifier(let name):
            return "不支持的修饰键: \(name)"
        case .unsupportedTrigger(let name):
            return "不支持的触发键: \(name)"
        }
    }
}

public enum HotkeyAction: Sendable, Equatable {
    case triggered
    case captureStarted(slot: Int)
    case captureCompleted(slot: Int, spec: String)
    case captureCancelled
    case captureRequiresModifier
    case captureInvalid(spec: String, reason: String)
}

/// Dual-slot shortcut matcher and interactive shortcut capture state machine.
public final class HotkeyEngine: @unchecked Sendable {
    public static let modifierNames: Set<String> = [
        "left_ctrl", "right_ctrl",
        "left_alt", "right_alt",
        "left_cmd", "right_cmd",
        "left_shift", "right_shift",
    ]

    public static let singleKeyNames: Set<String> = modifierNames.union(["space", "f18", "f19"])

    public static func parseHotkey(_ spec: String) throws -> HotkeySpec {
        let parts = spec
            .split(separator: "+")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty }
        guard !parts.isEmpty else {
            throw HotkeyParseError.empty
        }
        if parts.count == 1 {
            let name = parts[0]
            guard singleKeyNames.contains(name) else {
                throw HotkeyParseError.unsupportedSingleKey(name)
            }
            return HotkeySpec(raw: name, requiredMods: [], trigger: name)
        }
        var mods = Set<String>()
        for modName in parts.dropLast() {
            guard modifierNames.contains(modName) else {
                throw HotkeyParseError.unsupportedModifier(modName)
            }
            mods.insert(modName)
        }
        let trigger = parts[parts.count - 1]
        if singleKeyNames.contains(trigger) || trigger.count == 1 {
            let canonical = (parts.dropLast() + [trigger]).joined(separator: "+")
            return HotkeySpec(raw: canonical, requiredMods: mods, trigger: trigger)
        }
        throw HotkeyParseError.unsupportedTrigger(trigger)
    }

    public static func normalizeCharEvent(_ event: KeyEvent) -> String? {
        if event.name != nil { return nil }
        if let char = event.char, let scalar = char.unicodeScalars.first {
            let code = scalar.value
            if code >= 1 && code <= 26 {
                // Ctrl+A..Z arrives as ASCII control char on macOS
                if let letter = UnicodeScalar(code + UInt32(UnicodeScalar("a").value) - 1) {
                    return String(letter)
                }
            }
            return char.lowercased()
        }
        if event.vk == 6 {
            return "z"
        }
        return nil
    }

    private let lock = NSLock()
    private let clock: @Sendable () -> Double
    private let debounceSecs: Double
    private let stuckReleaseSecs: Double

    private var slot1: HotkeySpec
    private var slot2: HotkeySpec?
    public private(set) var invalidSecondaryReason: String?

    private var pressedMods = Set<String>()
    private var comboActive = false
    private var lastTriggerAt: Double = -.infinity
    private var lastTriggerEventAt: Double = -.infinity
    private var _lastEventConsumed = false
    private var suppressedTriggers = Set<String>()

    private var capturing = false
    private var captureSlot = 1
    private var captureMods: [String] = []
    private var captureOtherPressed = false

    public init(
        primary: String,
        secondary: String = "",
        clock: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime },
        debounceSecs: Double = 0.35,
        stuckReleaseSecs: Double = 0.25
    ) throws {
        self.clock = clock
        self.debounceSecs = debounceSecs
        self.stuckReleaseSecs = stuckReleaseSecs
        self.slot1 = try Self.parseHotkey(primary)

        let trimmedSecondary = secondary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSecondary.isEmpty {
            do {
                self.slot2 = try Self.parseHotkey(trimmedSecondary)
            } catch {
                self.invalidSecondaryReason = error.localizedDescription
            }
        }
    }

    public var primarySpec: String {
        lock.withLock { slot1.raw }
    }

    public var secondarySpec: String {
        lock.withLock { slot2?.raw ?? "" }
    }

    public var display: String {
        lock.withLock {
            if let s2 = slot2 {
                return "\(slot1.raw) / \(s2.raw)"
            }
            return slot1.raw
        }
    }

    public var isCapturing: Bool {
        lock.withLock { capturing }
    }

    public var lastEventConsumed: Bool {
        lock.withLock { _lastEventConsumed }
    }

    public func beginCapture(slot: Int = 1) -> HotkeyAction {
        precondition(slot == 1 || slot == 2, "Unsupported hotkey slot: \(slot)")
        return lock.withLock {
            capturing = true
            captureSlot = slot
            captureMods = []
            captureOtherPressed = false
            return .captureStarted(slot: slot)
        }
    }

    public func cancelCapture() -> HotkeyAction {
        lock.withLock {
            resetCaptureLocked()
            return .captureCancelled
        }
    }

    public func clearSecondary() {
        lock.withLock {
            slot2 = nil
        }
    }

    public func onPress(_ event: KeyEvent) -> HotkeyAction? {
        lock.withLock {
            _lastEventConsumed = false
            let isModifier = event.name.map { Self.modifierNames.contains($0) } ?? false

            if capturing {
                if !isModifier {
                    _lastEventConsumed = true
                    if let trig = Self.eventTriggerKey(event) {
                        suppressedTriggers.insert(trig)
                    }
                }
                return handleCapturePressLocked(event)
            }

            if let name = event.name, Self.modifierNames.contains(name) {
                pressedMods.insert(name)
            }

            if matchesAnyComboLocked(event) {
                if !isModifier {
                    _lastEventConsumed = true
                    if let trig = Self.eventTriggerKey(event) {
                        suppressedTriggers.insert(trig)
                    }
                }
                let now = clock()
                if comboActive && (now - lastTriggerEventAt > stuckReleaseSecs) {
                    comboActive = false
                }
                lastTriggerEventAt = now
                if !comboActive {
                    comboActive = true
                    if now - lastTriggerAt >= debounceSecs {
                        lastTriggerAt = now
                        return .triggered
                    }
                }
            }
            return nil
        }
    }

    public func onRelease(_ event: KeyEvent) -> HotkeyAction? {
        lock.withLock {
            _lastEventConsumed = false
            let isModifier = event.name.map { Self.modifierNames.contains($0) } ?? false

            if !isModifier, let trig = Self.eventTriggerKey(event), suppressedTriggers.contains(trig) {
                suppressedTriggers.remove(trig)
                _lastEventConsumed = true
            }

            if capturing {
                return handleCaptureReleaseLocked(event)
            }

            if let name = event.name {
                pressedMods.remove(name)
            }
            if matchesAnyTriggerLocked(event) || !anyModsSatisfiedLocked() {
                comboActive = false
            }
            return nil
        }
    }

    // MARK: - Private helpers (caller holds `lock`)

    private static func eventTriggerKey(_ event: KeyEvent) -> String? {
        event.name ?? normalizeCharEvent(event)
    }

    private func resetCaptureLocked() {
        capturing = false
        captureMods = []
        captureOtherPressed = false
    }

    private func finishCaptureLocked(_ specText: String) -> HotkeyAction {
        let slot = captureSlot
        resetCaptureLocked()
        do {
            let parsed = try Self.parseHotkey(specText)
            if slot == 2 {
                slot2 = parsed
            } else {
                slot1 = parsed
            }
            return .captureCompleted(slot: slot, spec: parsed.raw)
        } catch {
            return .captureInvalid(spec: specText, reason: error.localizedDescription)
        }
    }

    private func handleCapturePressLocked(_ event: KeyEvent) -> HotkeyAction? {
        if event.name == "esc" {
            resetCaptureLocked()
            return .captureCancelled
        }
        if let name = event.name, Self.modifierNames.contains(name) {
            if !captureMods.contains(name) {
                captureMods.append(name)
            }
            return nil
        }

        captureOtherPressed = true
        let trigName: String? = if let name = event.name, Self.singleKeyNames.contains(name) {
            name
        } else {
            Self.normalizeCharEvent(event)
        }
        guard let trigName, !trigName.isEmpty else { return nil }

        if captureMods.isEmpty && trigName != "f18" && trigName != "f19" {
            return .captureRequiresModifier
        }
        let spec = (captureMods + [trigName]).joined(separator: "+")
        return finishCaptureLocked(spec)
    }

    private func handleCaptureReleaseLocked(_ event: KeyEvent) -> HotkeyAction? {
        if let name = event.name,
           Self.modifierNames.contains(name),
           !captureOtherPressed,
           captureMods.count == 1,
           captureMods[0] == name
        {
            return finishCaptureLocked(name)
        }
        if let name = event.name {
            captureMods.removeAll { $0 == name }
        }
        return nil
    }

    private func activeSpecsLocked() -> [HotkeySpec] {
        if let s2 = slot2 {
            return [slot1, s2]
        }
        return [slot1]
    }

    private static func matchesTrigger(_ event: KeyEvent, trigger: String) -> Bool {
        if singleKeyNames.contains(trigger) {
            return event.name == trigger
        }
        return normalizeCharEvent(event) == trigger
    }

    private func matchesAnyTriggerLocked(_ event: KeyEvent) -> Bool {
        activeSpecsLocked().contains { Self.matchesTrigger(event, trigger: $0.trigger) }
    }

    private func matchesAnyComboLocked(_ event: KeyEvent) -> Bool {
        for spec in activeSpecsLocked() {
            guard Self.matchesTrigger(event, trigger: spec.trigger) else { continue }
            let isCtrlChar: Bool = {
                guard event.name == nil,
                      let char = event.char,
                      let scalar = char.unicodeScalars.first,
                      scalar.value >= 1 && scalar.value <= 26
                else { return false }
                return spec.requiredMods.contains("left_ctrl")
            }()
            if spec.requiredMods.isSubset(of: pressedMods) || isCtrlChar {
                return true
            }
        }
        return false
    }

    private func anyModsSatisfiedLocked() -> Bool {
        activeSpecsLocked().contains { $0.requiredMods.isSubset(of: pressedMods) }
    }
}
