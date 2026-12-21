import AppKit
import AVFoundation
import Foundation
import SayItCore
import ServiceManagement

@main
struct SayItMain {
    static func main() {
        if CommandLine.arguments.contains("--benchmark-refiner") {
            let mainRunLoop = CFRunLoopGetMain()
            Task.detached(priority: .userInitiated) {
                await RefinerBenchmark.run()
                CFRunLoopStop(mainRunLoop)
            }
            CFRunLoopRun()
            return
        }

        if CommandLine.arguments.contains("--benchmark-asr") {
            let args = CommandLine.arguments
            let mainRunLoop = CFRunLoopGetMain()
            Task.detached(priority: .userInitiated) {
                await ASRBenchmark.run(args: args)
                CFRunLoopStop(mainRunLoop)
            }
            CFRunLoopRun()
            return
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = SayItAppDelegate()
        app.delegate = delegate
        app.run()
    }
}

@MainActor
final class SayItAppDelegate: NSObject, NSApplicationDelegate, FeedbackSink {
    private var settingsStore: SettingsStore!
    private var dictionary: UserDictionary!
    private var hotkeyEngine: HotkeyEngine!
    private var hotkeyBridge: CGEventHotkeyBridge!
    private var transcriber: MLXTranscriber!
    private var refiner: MLXTextRefiner!
    private var session: DictationSession!
    private var hud: FloatingHUD!
    private var soundPlayer: SystemSoundPlayer!
    private let onboarding = OnboardingWindowController()

    private var latestModelState: MLXTranscriber.LoadState = .idle(preset: .large17B)
    private var latestRefinerState: MLXTextRefiner.LoadState = .disabled
    private var modelStatusText: String = "Qwen3-ASR 1.7B · 加载中..."
    private var refinerStatusText: String = "关闭"
    private var refinerFailed: Bool = false
    private var lastRawTranscript: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("SayIt", isDirectory: true)
        let dictURL = appSupport.appendingPathComponent("dictionary.json")
        UserDictionary.ensureDefaultFile(at: dictURL)

        settingsStore = SettingsStore()
        let cfg = settingsStore.current
        latestModelState = .idle(preset: cfg.modelPreset)
        latestRefinerState = cfg.refinerPreset.isEnabled
            ? .loading(preset: cfg.refinerPreset, progress: 0.0, message: "等待加载 \(cfg.refinerPreset.shortName)...")
            : .disabled
        modelStatusText = "Qwen3-ASR \(cfg.modelPreset.shortName) · 加载中..."
        refinerStatusText = cfg.refinerPreset.isEnabled ? "\(cfg.refinerPreset.shortName) · 加载中..." : "关闭"

        dictionary = UserDictionary(url: dictURL) { msg in
            fputs("\(msg)\n", stderr)
        }
        soundPlayer = SystemSoundPlayer(settingsStore: settingsStore)
        hud = FloatingHUD(hudVisible: cfg.hudEnabled)

        do {
            hotkeyEngine = try HotkeyEngine(primary: cfg.hotkey, secondary: cfg.hotkey2)
        } catch {
            hotkeyEngine = try! HotkeyEngine(primary: AppSettings.defaultHotkey)
        }

        transcriber = MLXTranscriber(
            initialPreset: cfg.modelPreset,
            useHFMirror: cfg.useHFMirror
        ) { [weak self] state in
            Task { @MainActor [weak self] in
                self?.handleModelState(state)
            }
        }

        refiner = MLXTextRefiner(
            initialPreset: cfg.refinerPreset,
            useHFMirror: cfg.useHFMirror,
            initialHotwords: dictionary.hotwordsList(limit: TextRefinerPrompt.maxHotwords)
        ) { [weak self] state in
            Task { @MainActor [weak self] in
                self?.handleRefinerState(state)
            }
        }

        session = DictationSession(
            settingsStore: settingsStore,
            dictionary: dictionary,
            recorder: AVAudioRecorderAdapter(),
            transcriber: transcriber,
            refiner: refiner,
            inserter: MacOSPasteInserter(),
            feedback: self
        )

        hud.setupStatusBar(
            callbacks: MenuCallbacks(
                onToggleRecord: { [weak self] in self?.handleToggleRecordRequest() },
                onSelectModel: { [weak self] preset in self?.selectModel(preset) },
                onSelectRefiner: { [weak self] preset in self?.selectRefiner(preset) },
                onRetryRefiner: { [weak self] in self?.retryRefiner() },
                onToggleMirror: { [weak self] in self?.toggleMirrorFromMenu() },
                onCopyLastRawTranscript: { [weak self] in self?.copyLastRawTranscript() },
                onToggleHUD: { [weak self] in self?.toggleHUD() },
                onToggleSound: { [weak self] in self?.toggleSound() },
                onToggleRestoreClipboard: { [weak self] in self?.toggleRestoreClipboard() },
                onToggleLaunchAtLogin: { [weak self] in self?.toggleLaunchAtLogin() },
                onRecordHotkey: { [weak self] slot in self?.beginHotkeyCapture(slot: slot) },
                onEditDict: { [weak self] in self?.editDictionary() },
                onReloadDict: { [weak self] in self?.reloadDictionary() },
                onOpenPermissions: { [weak self] in self?.showOnboarding() },
                onOpenGitHub: { [weak self] in self?.openGitHub() },
                onQuit: { [weak self] in self?.quitApp() },
                getSnapshot: { [weak self] in self?.makeSnapshot() ?? MenuSnapshot(
                    appVersion: SayItCoreVersion.current,
                    modelStatus: "", activeModel: .large17B,
                    refinerStatus: "关闭", activeRefiner: .off, refinerFailed: false,
                    useHFMirror: false, lastRawTranscript: nil,
                    hotkeysDisplay: "", hotkey1: "", hotkey2: "",
                    hudVisible: true, soundEnabled: true, restoreClipboard: true,
                    launchAtLogin: false, sessionActive: false, dictCount: 0
                ) }
            ),
            getAudioLevel: { [weak self] in self?.session.audioLevel ?? 0 }
        )

        hotkeyBridge = CGEventHotkeyBridge(engine: hotkeyEngine) { [weak self] action in
            Task { @MainActor [weak self] in
                self?.handleHotkeyAction(action)
            }
        }

        let hasCache = MLXTranscriber.hasLocalCache(for: cfg.modelPreset)

        // Start loading the selected model(s) immediately in background
        let initialHotwords = dictionary.hotwordsList(limit: TextRefinerPrompt.maxHotwords)
        Task {
            await transcriber.preload()
            await refiner.preload(hotwords: initialHotwords)
        }

        // Show onboarding if permissions are missing OR model isn't cached yet
        if PermissionsManager.currentSnapshot().allGranted, hotkeyBridge.start() {
            if !hasCache {
                showOnboarding()
            }
        } else {
            hud.setMenuBarTitle("⚠️")
            showOnboarding()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotkeyBridge?.stop()
        session?.close()
    }

    // MARK: - FeedbackSink

    nonisolated func onSessionEvent(_ event: SessionEvent) {
        Task { @MainActor [weak self] in
            self?.handleSessionEvent(event)
        }
    }

    private func handleSessionEvent(_ event: SessionEvent) {
        switch event {
        case .recordingStarted:
            soundPlayer.playStart()
            hud.startRecordingIndicator()
        case .recordingStopped:
            hud.stopRecordingIndicator()
            soundPlayer.playStop()
        case .recordingTooShort(let dur):
            hud.setMenuBarTitle("🎙")
            hud.showMessage(String(format: "录音太短 (%.2fs)", dur), autoHideAfter: 1.5)
        case .transcribingStarted:
            hud.setMenuBarTitle("⏳")
            hud.showMessage("识别中...")
        case .refiningStarted:
            hud.setMenuBarTitle("✨")
            hud.showMessage("精修中...")
        case .emptyResult(_, _, let peak, _):
            hud.setMenuBarTitle("🎙")
            soundPlayer.playError()
            let hint = peak < 0.01 ? "未检测到声音" : "未识别到内容"
            hud.showMessage(hint, autoHideAfter: 2.0)
        case .transcribed(let text, let rawText, let wasRefined, _, _):
            lastRawTranscript = (wasRefined && text != rawText) ? rawText : nil
            hud.setMenuBarTitle("🎙")
            hud.hide()
            soundPlayer.playDone()
        case .failed(let reason):
            hud.stopRecordingIndicator()
            hud.setMenuBarTitle("🎙")
            soundPlayer.playError()
            hud.showMessage("❌ \(reason)", autoHideAfter: 3.0)
        }
    }

    private func handleModelState(_ state: MLXTranscriber.LoadState) {
        latestModelState = state
        onboarding.updateModelState(state)

        switch state {
        case .idle(let preset):
            modelStatusText = "Qwen3-ASR \(preset.shortName) · 未加载"
        case .loading(let preset, let progress, _):
            let pct = Int(progress * 100)
            modelStatusText = "Qwen3-ASR \(preset.shortName) · 加载 \(pct)%"
            hud.setMenuBarTitle("⬇️")
        case .ready(let preset, let loadMs):
            modelStatusText = "Qwen3-ASR \(preset.shortName) · 就绪 (\(loadMs)ms)"
            if PermissionsManager.currentSnapshot().allGranted {
                hud.setMenuBarTitle("🎙")
            }
        case .failed(let preset, let reason):
            modelStatusText = "Qwen3-ASR \(preset.shortName) · 加载失败"
            hud.setMenuBarTitle("⚠️")
            hud.showMessage("❌ 模型加载失败: \(reason)", autoHideAfter: 4.0)
        }
    }

    private func handleRefinerState(_ state: MLXTextRefiner.LoadState) {
        latestRefinerState = state
        onboarding.updateRefinerState(state)
        switch state {
        case .disabled:
            refinerStatusText = "关闭"
            refinerFailed = false
        case .loading(let preset, let progress, _):
            let pct = Int(progress * 100)
            refinerStatusText = "\(preset.shortName) · 加载 \(pct)%"
            refinerFailed = false
        case .ready(let preset, let loadMs):
            refinerStatusText = "\(preset.shortName) · 就绪 (\(loadMs)ms)"
            refinerFailed = false
        case .failed(let preset, let reason):
            refinerStatusText = "\(preset.shortName) · 加载失败"
            refinerFailed = true
            if !session.isActive {
                hud.showMessage("❌ 精修模型加载失败: \(reason)", autoHideAfter: 4.0)
            }
        }
    }

    private func handleHotkeyAction(_ action: HotkeyAction) {
        switch action {
        case .triggered:
            session.toggle()
        case .captureStarted(let slot):
            let label = slot == 2 ? "副快捷键" : "主快捷键"
            hud.showMessage("请按下新的\(label) (ESC 取消)")
        case .captureCompleted(let slot, let spec):
            settingsStore.update { cfg in
                if slot == 2 { cfg.hotkey2 = spec } else { cfg.hotkey = spec }
            }
            hud.showMessage("✓ 快捷键已更新: \(spec)", autoHideAfter: 2.0)
        case .captureCancelled:
            hud.showMessage("已取消快捷键录制", autoHideAfter: 1.5)
        case .captureRequiresModifier:
            hud.showMessage("请配合修饰键 (如 Ctrl/Opt/Cmd)", autoHideAfter: 2.0)
        case .captureInvalid(_, let reason):
            hud.showMessage("❌ \(reason)", autoHideAfter: 2.5)
        }
    }

    // MARK: - Menu Actions

    private func selectModel(_ preset: ASRModelPreset) {
        let updated = settingsStore.update { $0.modelPreset = preset }
        let hasCache = MLXTranscriber.hasLocalCache(for: preset)
        Task {
            await transcriber.switchModel(to: preset, useMirror: updated.useHFMirror)
        }
        if !hasCache {
            showOnboarding()
        }
    }

    private func selectRefiner(_ preset: RefinerModelPreset) {
        let updated = settingsStore.update { $0.refinerPreset = preset }
        if !preset.isEnabled {
            lastRawTranscript = nil
            hud.showMessage("已关闭文本精修，已释放内存", autoHideAfter: 1.8)
        }
        let hotwords = dictionary.hotwordsList(limit: TextRefinerPrompt.maxHotwords)
        Task {
            await refiner.switchPreset(to: preset, useMirror: updated.useHFMirror, hotwords: hotwords)
        }
    }

    private func retryRefiner() {
        let useMirror = settingsStore.current.useHFMirror
        let hotwords = dictionary.hotwordsList(limit: TextRefinerPrompt.maxHotwords)
        Task {
            await refiner.retryLoad(useMirror: useMirror, hotwords: hotwords)
        }
    }

    private func toggleMirrorFromMenu() {
        let updated = settingsStore.update { $0.useHFMirror.toggle() }
        Task {
            await transcriber.setUseHFMirror(updated.useHFMirror)
            await refiner.setUseHFMirror(updated.useHFMirror)
        }
        let msg = updated.useHFMirror ? "✓ 已开启 hf-mirror.com 国内镜像" : "已切回 HuggingFace 官方源"
        hud.showMessage(msg, autoHideAfter: 1.8)
    }

    private func copyLastRawTranscript() {
        guard let raw = lastRawTranscript else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(raw, forType: .string)
        hud.showMessage("✓ 已复制上次原始转写", autoHideAfter: 1.8)
    }

    private func toggleHUD() {
        let updated = settingsStore.update { $0.hudEnabled.toggle() }
        hud.setHUDVisible(updated.hudEnabled)
    }

    private func toggleSound() {
        _ = settingsStore.update { $0.soundEnabled.toggle() }
    }

    private func toggleRestoreClipboard() {
        _ = settingsStore.update { $0.restoreClipboard.toggle() }
    }

    private func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
                hud.showMessage("已关闭开机自动启动", autoHideAfter: 1.8)
            } else {
                try service.register()
                hud.showMessage("✓ 已开启开机自动启动", autoHideAfter: 1.8)
            }
        } catch {
            hud.showMessage("❌ 设置开机自启失败: \(error.localizedDescription)", autoHideAfter: 3.0)
        }
    }

    private func handleToggleRecordRequest() {
        guard ensureReadyForInput() else { return }
        session.toggle()
    }

    private func beginHotkeyCapture(slot: Int) {
        guard ensureReadyForInput() else { return }
        let action = hotkeyEngine.beginCapture(slot: slot)
        handleHotkeyAction(action)
    }

    private func ensureReadyForInput() -> Bool {
        if PermissionsManager.currentSnapshot().allGranted, hotkeyBridge.start() {
            return true
        }
        showOnboarding()
        return false
    }

    private func showOnboarding() {
        let cfg = settingsStore.current
        onboarding.show(
            initialModel: cfg.modelPreset,
            initialRefiner: cfg.refinerPreset,
            initialUseMirror: cfg.useHFMirror,
            initialModelState: latestModelState,
            initialRefinerState: latestRefinerState,
            onActivate: { [weak self] in
                guard let self else { return false }
                return self.hotkeyBridge.start()
            },
            onSelectModel: { [weak self] preset, useMirror in
                guard let self else { return }
                _ = self.settingsStore.update {
                    $0.modelPreset = preset
                    $0.useHFMirror = useMirror
                }
                Task {
                    await self.transcriber.switchModel(to: preset, useMirror: useMirror)
                }
            },
            onSelectRefiner: { [weak self] preset, useMirror in
                guard let self else { return }
                _ = self.settingsStore.update {
                    $0.refinerPreset = preset
                    $0.useHFMirror = useMirror
                }
                if !preset.isEnabled {
                    self.lastRawTranscript = nil
                }
                let hotwords = self.dictionary.hotwordsList(limit: TextRefinerPrompt.maxHotwords)
                Task {
                    await self.refiner.switchPreset(to: preset, useMirror: useMirror, hotwords: hotwords)
                }
            },
            onRetryDownload: { [weak self] useMirror in
                guard let self else { return }
                _ = self.settingsStore.update { $0.useHFMirror = useMirror }
                Task {
                    await self.transcriber.retryLoad(useMirror: useMirror)
                }
            },
            onRetryRefiner: { [weak self] useMirror in
                guard let self else { return }
                _ = self.settingsStore.update { $0.useHFMirror = useMirror }
                let hotwords = self.dictionary.hotwordsList(limit: TextRefinerPrompt.maxHotwords)
                Task {
                    await self.refiner.retryLoad(useMirror: useMirror, hotwords: hotwords)
                }
            },
            onToggleMirror: { [weak self] useMirror in
                guard let self else { return }
                _ = self.settingsStore.update { $0.useHFMirror = useMirror }
                Task {
                    await self.transcriber.setUseHFMirror(useMirror)
                    await self.refiner.setUseHFMirror(useMirror)
                }
            },
            onComplete: { [weak self] in
                guard let self else { return }
                self.hud.setMenuBarTitle("🎙")
                self.hud.showMessage("✓ 已就绪，按 \(self.hotkeyEngine.primarySpec) 开始语音输入", autoHideAfter: 2.5)
            }
        )
    }

    private func editDictionary() {
        NSWorkspace.shared.open(dictionary.url)
    }

    private func reloadDictionary() {
        _ = dictionary.reload(force: true)
        let hotwords = dictionary.hotwordsList(limit: TextRefinerPrompt.maxHotwords)
        Task {
            await refiner.warmPrefixCache(hotwords: hotwords)
        }
        hud.showMessage("✓ 热词已重载 (\(dictionary.count()) 个)", autoHideAfter: 1.8)
    }

    private func openGitHub() {
        if let url = URL(string: "https://github.com/lihuacai168/sayit") {
            NSWorkspace.shared.open(url)
        }
    }

    private func quitApp() {
        hotkeyBridge?.stop()
        session?.close()
        NSApplication.shared.terminate(nil)
    }

    private func makeSnapshot() -> MenuSnapshot {
        let cfg = settingsStore.current
        let version = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return MenuSnapshot(
            appVersion: (version?.isEmpty == false) ? version! : SayItCoreVersion.current,
            modelStatus: modelStatusText,
            activeModel: cfg.modelPreset,
            refinerStatus: refinerStatusText,
            activeRefiner: cfg.refinerPreset,
            refinerFailed: refinerFailed,
            useHFMirror: cfg.useHFMirror,
            lastRawTranscript: lastRawTranscript,
            hotkeysDisplay: hotkeyEngine.display,
            hotkey1: hotkeyEngine.primarySpec,
            hotkey2: hotkeyEngine.secondarySpec,
            hudVisible: cfg.hudEnabled,
            soundEnabled: cfg.soundEnabled,
            restoreClipboard: cfg.restoreClipboard,
            launchAtLogin: SMAppService.mainApp.status == .enabled,
            sessionActive: session.isActive,
            dictCount: dictionary.count()
        )
    }
}
