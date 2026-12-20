import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation

struct PermissionSnapshot: Equatable, Sendable {
    let microphone: Bool
    let accessibility: Bool
    let inputMonitoring: Bool

    var allGranted: Bool {
        microphone && accessibility && inputMonitoring
    }

    var grantedCount: Int {
        [microphone, accessibility, inputMonitoring].filter { $0 }.count
    }
}

enum PermissionsManager {
    static func currentSnapshot() -> PermissionSnapshot {
        PermissionSnapshot(
            microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
            accessibility: AXIsProcessTrusted(),
            inputMonitoring: CGPreflightListenEventAccess()
        )
    }

    static func requestMicrophone(completion: @escaping @Sendable (Bool) -> Void) {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .authorized:
            completion(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                completion(granted)
            }
        case .denied, .restricted:
            openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
            completion(false)
        @unknown default:
            openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
            completion(false)
        }
    }

    static func requestAccessibility() {
        _ = ensureAccessibilityPermission(prompt: true)
        openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    }

    static func requestInputMonitoring() {
        _ = CGRequestListenEventAccess()
        openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")
    }

    static func openSystemSettings(_ urlString: String) {
        guard let url = URL(string: urlString) else { return }
        DispatchQueue.main.async {
            NSWorkspace.shared.open(url)
        }
    }

    /// Relaunches the current `.app` bundle (needed on macOS when Input Monitoring
    /// is newly granted and TCC requires a fresh process for CGEventTap).
    @MainActor
    static func relaunchApp() {
        let bundleURL = Bundle.main.bundleURL
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        task.arguments = ["-n", bundleURL.path]
        try? task.run()
        NSApplication.shared.terminate(nil)
    }
}
