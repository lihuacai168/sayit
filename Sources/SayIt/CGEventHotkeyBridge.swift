import ApplicationServices
import Carbon.HIToolbox
import Foundation
import SayItCore

/// Global keyboard monitor backed by macOS `CGEventTap`.
/// Swallows matched non-modifier trigger keys so the frontmost app never beeps.
final class CGEventHotkeyBridge: @unchecked Sendable {
    private let engine: HotkeyEngine
    private let onAction: @Sendable (HotkeyAction) -> Void

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var activeModifierKeyCodes = Set<Int64>()

    init(engine: HotkeyEngine, onAction: @escaping @Sendable (HotkeyAction) -> Void) {
        self.engine = engine
        self.onAction = onAction
    }

    var isRunning: Bool {
        eventTap != nil
    }

    @discardableResult
    func start() -> Bool {
        if eventTap != nil { return true }
        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)

        let refcon = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let bridge = Unmanaged<CGEventHotkeyBridge>.fromOpaque(refcon).takeUnretainedValue()
                return bridge.handleEvent(type: type, event: event)
            },
            userInfo: refcon
        ) else {
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        self.eventTap = tap
        self.runLoopSource = source
        return true
    }

    func stop() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        eventTap = nil
        runLoopSource = nil
    }

    private func handleEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)

        if type == .flagsChanged {
            guard let modName = Self.modifierName(for: keyCode) else {
                return Unmanaged.passUnretained(event)
            }
            let isDown = Self.isModifierPressed(keyCode: keyCode, flags: event.flags)
            let keyEvent = KeyEvent(name: modName, vk: Int(keyCode))
            let action: HotkeyAction?
            if isDown && !activeModifierKeyCodes.contains(keyCode) {
                activeModifierKeyCodes.insert(keyCode)
                action = engine.onPress(keyEvent)
            } else if !isDown && activeModifierKeyCodes.contains(keyCode) {
                activeModifierKeyCodes.remove(keyCode)
                action = engine.onRelease(keyEvent)
            } else {
                action = nil
            }
            if let action { onAction(action) }
            return Unmanaged.passUnretained(event)
        }

        let keyEvent = Self.keyEvent(from: event, keyCode: keyCode)
        let action: HotkeyAction? = switch type {
        case .keyDown:
            engine.onPress(keyEvent)
        case .keyUp:
            engine.onRelease(keyEvent)
        default:
            nil
        }

        let consumed = engine.lastEventConsumed
        if let action { onAction(action) }
        if consumed && (type == .keyDown || type == .keyUp) {
            return nil
        }
        return Unmanaged.passUnretained(event)
    }

    private static func modifierName(for keyCode: Int64) -> String? {
        switch Int(keyCode) {
        case kVK_Control: return "left_ctrl"
        case kVK_RightControl: return "right_ctrl"
        case kVK_Option: return "left_alt"
        case kVK_RightOption: return "right_alt"
        case kVK_Command: return "left_cmd"
        case kVK_RightCommand: return "right_cmd"
        case kVK_Shift: return "left_shift"
        case kVK_RightShift: return "right_shift"
        default: return nil
        }
    }

    private static func isModifierPressed(keyCode: Int64, flags: CGEventFlags) -> Bool {
        switch Int(keyCode) {
        case kVK_Control, kVK_RightControl: return flags.contains(.maskControl)
        case kVK_Option, kVK_RightOption: return flags.contains(.maskAlternate)
        case kVK_Command, kVK_RightCommand: return flags.contains(.maskCommand)
        case kVK_Shift, kVK_RightShift: return flags.contains(.maskShift)
        default: return false
        }
    }

    private static func keyEvent(from event: CGEvent, keyCode: Int64) -> KeyEvent {
        switch Int(keyCode) {
        case kVK_Space: return KeyEvent(name: "space", vk: Int(keyCode))
        case kVK_F18: return KeyEvent(name: "f18", vk: Int(keyCode))
        case kVK_F19: return KeyEvent(name: "f19", vk: Int(keyCode))
        case kVK_Escape: return KeyEvent(name: "esc", vk: Int(keyCode))
        default:
            if let mapped = Self.asciiChar(for: Int(keyCode)) {
                return KeyEvent(name: nil, char: mapped, vk: Int(keyCode))
            }
            var length = 0
            var chars = [UniChar](repeating: 0, count: 4)
            event.keyboardGetUnicodeString(maxStringLength: 4, actualStringLength: &length, unicodeString: &chars)
            let str = length > 0 ? String(utf16CodeUnits: chars, count: length) : nil
            return KeyEvent(name: nil, char: str, vk: Int(keyCode))
        }
    }

    /// Maps common ANSI keycodes directly so Ctrl+Z / Option+key still yield their base letter.
    private static func asciiChar(for vk: Int) -> String? {
        switch vk {
        case kVK_ANSI_A: return "a"
        case kVK_ANSI_B: return "b"
        case kVK_ANSI_C: return "c"
        case kVK_ANSI_D: return "d"
        case kVK_ANSI_E: return "e"
        case kVK_ANSI_F: return "f"
        case kVK_ANSI_G: return "g"
        case kVK_ANSI_H: return "h"
        case kVK_ANSI_I: return "i"
        case kVK_ANSI_J: return "j"
        case kVK_ANSI_K: return "k"
        case kVK_ANSI_L: return "l"
        case kVK_ANSI_M: return "m"
        case kVK_ANSI_N: return "n"
        case kVK_ANSI_O: return "o"
        case kVK_ANSI_P: return "p"
        case kVK_ANSI_Q: return "q"
        case kVK_ANSI_R: return "r"
        case kVK_ANSI_S: return "s"
        case kVK_ANSI_T: return "t"
        case kVK_ANSI_U: return "u"
        case kVK_ANSI_V: return "v"
        case kVK_ANSI_W: return "w"
        case kVK_ANSI_X: return "x"
        case kVK_ANSI_Y: return "y"
        case kVK_ANSI_Z: return "z"
        case kVK_ANSI_0: return "0"
        case kVK_ANSI_1: return "1"
        case kVK_ANSI_2: return "2"
        case kVK_ANSI_3: return "3"
        case kVK_ANSI_4: return "4"
        case kVK_ANSI_5: return "5"
        case kVK_ANSI_6: return "6"
        case kVK_ANSI_7: return "7"
        case kVK_ANSI_8: return "8"
        case kVK_ANSI_9: return "9"
        default: return nil
        }
    }
}
