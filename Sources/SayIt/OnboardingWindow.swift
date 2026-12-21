import AppKit
import SayItCore
import SwiftUI

@MainActor
final class OnboardingState: ObservableObject {
    @Published var snapshot: PermissionSnapshot = PermissionsManager.currentSnapshot()
    @Published var needsRelaunch: Bool = false
    @Published var selectedModel: ASRModelPreset
    @Published var selectedRefiner: RefinerModelPreset
    @Published var useHFMirror: Bool
    @Published var modelState: MLXTranscriber.LoadState
    @Published var refinerState: MLXTextRefiner.LoadState

    private var timer: Timer?
    private let onActivate: () -> Bool
    private let onSelectModel: (ASRModelPreset, Bool) -> Void
    private let onSelectRefiner: (RefinerModelPreset, Bool) -> Void
    private let onRetryDownload: (Bool) -> Void
    private let onRetryRefiner: (Bool) -> Void
    private let onToggleMirror: (Bool) -> Void
    private let onComplete: () -> Void

    init(
        initialModel: ASRModelPreset,
        initialRefiner: RefinerModelPreset,
        initialUseMirror: Bool,
        initialModelState: MLXTranscriber.LoadState,
        initialRefinerState: MLXTextRefiner.LoadState,
        onActivate: @escaping () -> Bool,
        onSelectModel: @escaping (ASRModelPreset, Bool) -> Void,
        onSelectRefiner: @escaping (RefinerModelPreset, Bool) -> Void,
        onRetryDownload: @escaping (Bool) -> Void,
        onRetryRefiner: @escaping (Bool) -> Void,
        onToggleMirror: @escaping (Bool) -> Void,
        onComplete: @escaping () -> Void
    ) {
        self.selectedModel = initialModel
        self.selectedRefiner = initialRefiner
        self.useHFMirror = initialUseMirror
        self.modelState = initialModelState
        self.refinerState = initialRefinerState
        self.onActivate = onActivate
        self.onSelectModel = onSelectModel
        self.onSelectRefiner = onSelectRefiner
        self.onRetryDownload = onRetryDownload
        self.onRetryRefiner = onRetryRefiner
        self.onToggleMirror = onToggleMirror
        self.onComplete = onComplete
    }

    var canFinish: Bool {
        snapshot.allGranted && modelState.isReady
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

    func updateModelState(_ newState: MLXTranscriber.LoadState) {
        modelState = newState
        selectedModel = newState.preset
    }

    func updateRefinerState(_ newState: MLXTextRefiner.LoadState) {
        refinerState = newState
        selectedRefiner = newState.preset
    }

    func chooseModel(_ preset: ASRModelPreset) {
        selectedModel = preset
        onSelectModel(preset, useHFMirror)
    }

    func chooseRefiner(_ preset: RefinerModelPreset) {
        selectedRefiner = preset
        onSelectRefiner(preset, useHFMirror)
    }

    func setMirror(_ enabled: Bool) {
        useHFMirror = enabled
        onToggleMirror(enabled)
    }

    func retryModelDownload() {
        onRetryDownload(useHFMirror)
    }

    func retryRefinerDownload() {
        onRetryRefiner(useHFMirror)
    }

    func refresh() {
        let latest = PermissionsManager.currentSnapshot()
        snapshot = latest
        if latest.allGranted {
            needsRelaunch = !onActivate()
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
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Text("🎙")
                    .font(.system(size: 36))
                VStack(alignment: .leading, spacing: 4) {
                    Text("欢迎使用 SayIt")
                        .font(.title2.bold())
                    Text("完成系统权限授权与离线语音模型准备后，即可随时按下快捷键语音输入。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            VStack(spacing: 10) {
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

                ModelSetupCard(state: state)

                RefinerSetupCard(state: state)
            }

            Divider()

            HStack {
                statusFooter
                Spacer()
                Button {
                    state.finishOrRelaunch()
                } label: {
                    Text(state.needsRelaunch ? "立即重启生效" : "开始使用 SayIt")
                        .frame(minWidth: 132)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!state.canFinish)
            }
        }
        .padding(20)
        .frame(width: 580)
    }

    @ViewBuilder
    private var statusFooter: some View {
        if !state.snapshot.allGranted {
            Text("已完成 \(state.snapshot.grantedCount) / 3 项权限授权（开启后自动刷新）")
                .font(.footnote)
                .foregroundStyle(.secondary)
        } else if !state.modelState.isReady {
            Label("权限已就绪，正在准备离线语音模型...", systemImage: "arrow.down.circle.fill")
                .font(.footnote)
                .foregroundStyle(.blue)
        } else if state.needsRelaunch {
            Label("全部就绪，需重启一次使输入监控生效", systemImage: "arrow.clockwise.circle.fill")
                .font(.footnote)
                .foregroundStyle(.orange)
        } else {
            Label("权限与离线模型已全部就绪！", systemImage: "checkmark.circle.fill")
                .font(.footnote)
                .foregroundStyle(.green)
        }
    }
}

private struct ModelSetupCard: View {
    @ObservedObject var state: OnboardingState

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: statusIcon)
                    .font(.system(size: 20))
                    .foregroundStyle(statusColor)
                    .frame(width: 26)

                VStack(alignment: .leading, spacing: 2) {
                    Text("4. 离线语音模型 (MLX GPU)")
                        .font(.headline)
                    Text("首次使用会自动下载到本地，之后完全离线运行，随时可在菜单栏切换。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if case .ready(_, let loadMs) = state.modelState {
                    Text("已就绪 (\(loadMs)ms)")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(.green.opacity(0.12), in: Capsule())
                }
            }

            HStack(spacing: 8) {
                ForEach(ASRModelPreset.allCases) { preset in
                    let isSelected = state.selectedModel == preset
                    Button {
                        state.chooseModel(preset)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                                Text(asrCardTitle(for: preset))
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                            }
                            Text(preset.sizeHint)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .padding(.leading, 22)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(
                            isSelected ? Color.accentColor.opacity(0.1) : Color(nsColor: .windowBackgroundColor),
                            in: RoundedRectangle(cornerRadius: 8)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(isSelected ? Color.accentColor.opacity(0.6) : Color.secondary.opacity(0.2), lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            switch state.modelState {
            case .loading(_, let progress, let message):
                VStack(alignment: .leading, spacing: 4) {
                    if progress > 0.005 {
                        ProgressView(value: min(max(progress, 0.0), 1.0))
                            .progressViewStyle(.linear)
                    } else {
                        ProgressView()
                            .progressViewStyle(.linear)
                    }
                    HStack {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                        if progress > 0.005 {
                            Text("\(Int(progress * 100))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            case .failed(_, let reason):
                HStack(spacing: 8) {
                    Text("下载/加载失败：\(reason)")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                    Spacer()
                    Button("重试下载") {
                        state.retryModelDownload()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            case .idle:
                HStack {
                    Text("尚未加载模型")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("立即下载") {
                        state.retryModelDownload()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            case .ready:
                EmptyView()
            }

            HStack {
                Toggle("使用国内镜像 (hf-mirror.com) 加速下载", isOn: Binding(
                    get: { state.useHFMirror },
                    set: { state.setMirror($0) }
                ))
                .toggleStyle(.checkbox)
                .font(.caption)
                Spacer()
            }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(state.modelState.isReady ? Color.green.opacity(0.35) : Color.secondary.opacity(0.2), lineWidth: 1)
        )
    }

    private var statusIcon: String {
        switch state.modelState {
        case .ready: return "checkmark.circle.fill"
        case .failed: return "xmark.circle.fill"
        case .loading, .idle: return "arrow.down.circle.fill"
        }
    }

    private var statusColor: Color {
        switch state.modelState {
        case .ready: return .green
        case .failed: return .red
        case .loading, .idle: return .blue
        }
    }

    private func asrCardTitle(for preset: ASRModelPreset) -> String {
        switch preset {
        case .large17B: return "1.7B (8-bit 高精度)"
        case .large17B4Bit: return "1.7B (4-bit 均衡)"
        case .small06B: return "0.6B (轻量极速)"
        }
    }
}

private struct RefinerSetupCard: View {
    @ObservedObject var state: OnboardingState

    private let columns = [
        GridItem(.flexible(), spacing: 8),
        GridItem(.flexible(), spacing: 8),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: statusIcon)
                    .font(.system(size: 20))
                    .foregroundStyle(statusColor)
                    .frame(width: 26)

                VStack(alignment: .leading, spacing: 2) {
                    Text("5. 文本精修模型 (可选 · MLX LLM)")
                        .font(.headline)
                    Text("自动去除“嗯/啊/那个”等语气词并润色长句标点，默认关闭，不阻塞开始使用。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                statusBadge
            }

            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(RefinerModelPreset.allCases) { preset in
                    let isSelected = state.selectedRefiner == preset
                    Button {
                        state.chooseRefiner(preset)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                                Text(cardTitle(for: preset))
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                            }
                            Text(cardHint(for: preset))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.leading, 20)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(
                            isSelected ? Color.accentColor.opacity(0.1) : Color(nsColor: .windowBackgroundColor),
                            in: RoundedRectangle(cornerRadius: 8)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(isSelected ? Color.accentColor.opacity(0.6) : Color.secondary.opacity(0.2), lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            switch state.refinerState {
            case .loading(_, let progress, let message):
                VStack(alignment: .leading, spacing: 4) {
                    if progress > 0.005 {
                        ProgressView(value: min(max(progress, 0.0), 1.0))
                            .progressViewStyle(.linear)
                    } else {
                        ProgressView()
                            .progressViewStyle(.linear)
                    }
                    HStack {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                        if progress > 0.005 {
                            Text("\(Int(progress * 100))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            case .failed(_, let reason):
                HStack(spacing: 8) {
                    Text("下载/加载失败：\(reason)")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                    Spacer()
                    Button("重试下载") {
                        state.retryRefinerDownload()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            case .disabled, .ready:
                EmptyView()
            }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(borderColor, lineWidth: 1)
        )
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch state.refinerState {
        case .ready(_, let loadMs):
            Text("已就绪 (\(loadMs)ms)")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.green)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(.green.opacity(0.12), in: Capsule())
        case .disabled:
            Text("未开启")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.secondary.opacity(0.12), in: Capsule())
        case .loading, .failed:
            EmptyView()
        }
    }

    private var statusIcon: String {
        switch state.refinerState {
        case .ready: return "sparkles"
        case .failed: return "xmark.circle.fill"
        case .loading: return "arrow.down.circle.fill"
        case .disabled: return "sparkles"
        }
    }

    private var statusColor: Color {
        switch state.refinerState {
        case .ready: return .green
        case .failed: return .red
        case .loading: return .blue
        case .disabled: return .secondary
        }
    }

    private var borderColor: Color {
        switch state.refinerState {
        case .ready: return Color.green.opacity(0.35)
        case .failed: return Color.red.opacity(0.35)
        case .loading, .disabled: return Color.secondary.opacity(0.2)
        }
    }

    private func cardTitle(for preset: RefinerModelPreset) -> String {
        switch preset {
        case .off: return "关闭 (纯语音识别)"
        case .small06B: return "Qwen3 0.6B (轻量极速)"
        case .medium17B: return "Qwen3 1.7B (均衡推荐)"
        case .large4B: return "Qwen3 4B (高精度)"
        }
    }

    private func cardHint(for preset: RefinerModelPreset) -> String {
        switch preset {
        case .off: return "零额外内存 · 最低延迟"
        case .small06B: return "约 400 MB · 4-bit · 8GB 友好"
        case .medium17B: return "约 970 MB · 4-bit · 16GB 推荐"
        case .large4B: return "约 2.3 GB · 4-bit · 32GB+ 推荐"
        }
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

    func show(
        initialModel: ASRModelPreset,
        initialRefiner: RefinerModelPreset,
        initialUseMirror: Bool,
        initialModelState: MLXTranscriber.LoadState,
        initialRefinerState: MLXTextRefiner.LoadState,
        onActivate: @escaping () -> Bool,
        onSelectModel: @escaping (ASRModelPreset, Bool) -> Void,
        onSelectRefiner: @escaping (RefinerModelPreset, Bool) -> Void,
        onRetryDownload: @escaping (Bool) -> Void,
        onRetryRefiner: @escaping (Bool) -> Void,
        onToggleMirror: @escaping (Bool) -> Void,
        onComplete: @escaping () -> Void
    ) {
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate(ignoringOtherApps: true)
            state?.updateModelState(initialModelState)
            state?.updateRefinerState(initialRefinerState)
            state?.refresh()
            return
        }

        let state = OnboardingState(
            initialModel: initialModel,
            initialRefiner: initialRefiner,
            initialUseMirror: initialUseMirror,
            initialModelState: initialModelState,
            initialRefinerState: initialRefinerState,
            onActivate: onActivate,
            onSelectModel: onSelectModel,
            onSelectRefiner: onSelectRefiner,
            onRetryDownload: onRetryDownload,
            onRetryRefiner: onRetryRefiner,
            onToggleMirror: onToggleMirror,
            onComplete: { [weak self] in
                self?.close()
                onComplete()
            }
        )
        self.state = state

        let hosting = NSHostingController(rootView: OnboardingView(state: state))
        let window = NSWindow(contentViewController: hosting)
        window.title = "SayIt 权限与模型设置"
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

    func updateModelState(_ newState: MLXTranscriber.LoadState) {
        state?.updateModelState(newState)
    }

    func updateRefinerState(_ newState: MLXTextRefiner.LoadState) {
        state?.updateRefinerState(newState)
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
