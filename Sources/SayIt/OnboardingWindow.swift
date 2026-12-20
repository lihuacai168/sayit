import AppKit
import SwiftUI

@MainActor
final class OnboardingState: ObservableObject {
    @Published var snapshot: PermissionSnapshot = PermissionsManager.currentSnapshot()
    @Published var needsRelaunch: Bool = false

    private var timer: Timer?
    private let onActivate: () -> Bool
    private let onComplete: () -> Void

    init(onActivate: @escaping () -> Bool, onComplete: @escaping () -> Void) {
        self.onActivate = onActivate
        self.onComplete = onComplete
    }

    func startPolling() {
        refresh()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refresh()
            }
        }
    }

    func stopPolling() {
        timer?.invalidate()
        timer = nil
    }

    func refresh() {
        let latest = PermissionsManager.currentSnapshot()
        snapshot = latest
        if latest.allGranted {
            if onActivate() {
                needsRelaunch = false
            } else {
                // macOS TCC often requires restarting the app after Input Monitoring is first enabled
                needsRelaunch = true
            }
        } else {
            needsRelaunch = false
        }
    }

    func finishOrRelaunch() {
        refresh()
        guard snapshot.allGranted else { return }
        if onActivate() {
            stopPolling()
            onComplete()
        } else {
            needsRelaunch = true
            PermissionsManager.relaunchApp()
        }
    }
}

private struct OnboardingView: View {
    @ObservedObject var state: OnboardingState

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Text("🎙")
                    .font(.system(size: 36))
                VStack(alignment: .leading, spacing: 4) {
                    Text("欢迎使用 SayIt")
                        .font(.title2.bold())
                    Text("完成以下 3 项系统权限授权后，快捷键录音与自动上屏即可正常启动。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            VStack(spacing: 12) {
                PermissionRow(
                    title: "1. 麦克风权限",
                    description: "用于录制你的语音并在本地通过 Apple Silicon MLX 转写。",
                    granted: state.snapshot.microphone,
                    actionTitle: "授权麦克风"
                ) {
                    PermissionsManager.requestMicrophone { _ in
                        Task { @MainActor in state.refresh() }
                    }
                }

                PermissionRow(
                    title: "2. 辅助功能权限",
                    description: "用于拦截全局快捷键（防止前台应用响铃）并自动 Cmd+V 上屏。",
                    granted: state.snapshot.accessibility,
                    actionTitle: "去开启"
                ) {
                    PermissionsManager.requestAccessibility()
                }

                PermissionRow(
                    title: "3. 输入监控权限",
                    description: "用于监听全局快捷键触发以及在菜单栏录制自定义快捷键。",
                    granted: state.snapshot.inputMonitoring,
                    actionTitle: "去开启"
                ) {
                    PermissionsManager.requestInputMonitoring()
                }
            }

            Divider()

            HStack {
                if state.snapshot.allGranted {
                    if state.needsRelaunch {
                        Label("权限已全部开启，需重启一次使输入监控生效", systemImage: "arrow.clockwise.circle.fill")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    } else {
                        Label("所有权限已就绪！", systemImage: "checkmark.circle.fill")
                            .font(.footnote)
                            .foregroundStyle(.green)
                    }
                } else {
                    Text("已完成 \(state.snapshot.grantedCount) / 3 项授权（开启开关后此处会自动刷新）")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    state.finishOrRelaunch()
                } label: {
                    Text(state.needsRelaunch ? "立即重启生效" : "开始使用 SayIt")
                        .frame(minWidth: 128)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!state.snapshot.allGranted)
            }
        }
        .padding(24)
        .frame(width: 520)
    }
}

private struct PermissionRow: View {
    let title: String
    let description: String
    let granted: Bool
    let actionTitle: String
    let action: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .font(.system(size: 20))
                .foregroundStyle(granted ? .green : .orange)
                .frame(width: 26)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline)
                Text(description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if granted {
                Text("已授权")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.green)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.green.opacity(0.12), in: Capsule())
            } else {
                Button(actionTitle, action: action)
                    .buttonStyle(.bordered)
            }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(granted ? Color.green.opacity(0.35) : Color.secondary.opacity(0.2), lineWidth: 1)
        )
    }
}

@MainActor
final class OnboardingWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var state: OnboardingState?

    func show(onActivate: @escaping () -> Bool, onComplete: @escaping () -> Void) {
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate(ignoringOtherApps: true)
            state?.refresh()
            return
        }

        let state = OnboardingState(
            onActivate: onActivate,
            onComplete: { [weak self] in
                self?.close()
                onComplete()
            }
        )
        self.state = state

        let hosting = NSHostingController(rootView: OnboardingView(state: state))
        let window = NSWindow(contentViewController: hosting)
        window.title = "SayIt 权限设置"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.center()
        window.level = .floating
        window.delegate = self

        self.window = window
        state.startPolling()

        NSApplication.shared.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func close() {
        state?.stopPolling()
        window?.orderOut(nil)
        window = nil
        state = nil
    }

    func windowWillClose(_ notification: Notification) {
        state?.stopPolling()
        window = nil
        state = nil
    }
}
