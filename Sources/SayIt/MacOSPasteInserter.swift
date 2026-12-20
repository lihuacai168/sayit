import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation
import SayItCore

/// Checks macOS Accessibility trust and optionally prompts the system permission dialog.
@discardableResult
func ensureAccessibilityPermission(prompt: Bool) -> Bool {
    let key = "AXTrustedCheckOptionPrompt" as CFString
    let options = [key: prompt] as CFDictionary
    return AXIsProcessTrustedWithOptions(options)
}

/// Inserts transcribed text at the active cursor via NSPasteboard + Cmd+V.
final class MacOSPasteInserter: TextInserter, @unchecked Sendable {
    func insert(_ text: String, restoreClipboard: Bool) {
        let previous: String? = restoreClipboard ? readClipboard() : nil
        writeClipboard(text)

        usleep(50_000) // 50 ms so pasteboard change settles before Cmd+V
        sendCmdV()

        if restoreClipboard, let previous {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
                self.writeClipboard(previous)
            }
        }
    }

    private func readClipboard() -> String? {
        if Thread.isMainThread {
            return NSPasteboard.general.string(forType: .string)
        }
        return DispatchQueue.main.sync {
            NSPasteboard.general.string(forType: .string)
        }
    }

    private func writeClipboard(_ text: String) {
        let work = {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(text, forType: .string)
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.sync(execute: work)
        }
    }

    private func sendCmdV() {
        let source = CGEventSource(stateID: .combinedSessionState)
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false)
        else {
            return
        }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
    }
}
