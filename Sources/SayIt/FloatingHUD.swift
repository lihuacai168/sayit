import AppKit
import Foundation
import QuartzCore
import SayItCore

struct MenuSnapshot: Sendable {
    let appVersion: String
    let modelStatus: String
    let activeModel: ASRModelPreset
    let refinerStatus: String
    let activeRefiner: RefinerModelPreset
    let refinerFailed: Bool
    let useHFMirror: Bool
    let lastRawTranscript: String?
    let hotkeysDisplay: String
    let hotkey1: String
    let hotkey2: String
    let hudVisible: Bool
    let soundEnabled: Bool
    let restoreClipboard: Bool
    let launchAtLogin: Bool
    let sessionActive: Bool
    let dictCount: Int
}

struct MenuCallbacks {
    let onToggleRecord: () -> Void
    let onSelectModel: (ASRModelPreset) -> Void
    let onSelectRefiner: (RefinerModelPreset) -> Void
    let onRetryRefiner: () -> Void
    let onToggleMirror: () -> Void
    let onCopyLastRawTranscript: () -> Void
    let onToggleHUD: () -> Void
    let onToggleSound: () -> Void
    let onToggleRestoreClipboard: () -> Void
    let onToggleLaunchAtLogin: () -> Void
    let onRecordHotkey: (Int) -> Void
    let onEditDict: () -> Void
    let onReloadDict: () -> Void
    let onOpenPermissions: () -> Void
    let onOpenGitHub: () -> Void
    let onQuit: () -> Void
    let getSnapshot: () -> MenuSnapshot
}

/// Plays macOS system sound cues when sound feedback is enabled.
final class SystemSoundPlayer: @unchecked Sendable {
    private let settingsStore: SettingsStore

    init(settingsStore: SettingsStore) {
        self.settingsStore = settingsStore
    }

    func playStart() { play(named: "Ping") }
    func playStop() { play(named: "Bottle") }
    func playDone() { play(named: "Glass") }
    func playError() { play(named: "Basso") }

    private func play(named name: String) {
        guard settingsStore.current.soundEnabled else { return }
        DispatchQueue.main.async {
            if let sound = NSSound(named: NSSound.Name(name)) {
                sound.volume = 0.8
                sound.play()
            }
        }
    }
}

/// Non-activating, always-on-top status pill + NSStatusBar menu.
@MainActor
final class FloatingHUD: NSObject, NSMenuDelegate {
    private static let waveBarCount = 7
    private static let waveBarWidth: CGFloat = 3.0
    private static let waveBarGap: CGFloat = 3.0
    private static let waveBarMinH: CGFloat = 4.0
    private static let waveBarMaxH: CGFloat = 22.0
    private static let waveProfile: [CGFloat] = [0.62, 0.80, 0.94, 1.0, 0.94, 0.80, 0.62]
    private static let pillHeight: CGFloat = 44.0

    private var hudVisible: Bool
    private var panel: NSPanel!
    private var label: NSTextField!
    private var waveBars: [CALayer] = []
    private var statusItem: NSStatusItem?
    private var callbacks: MenuCallbacks?

    private var hideToken: Int = 0
    private var recordingSince: Date?
    private var waveTimer: Timer?
    private var waveHistory: [CGFloat] = Array(repeating: 0, count: 7)
    private var getAudioLevel: (() -> Float)?

    init(hudVisible: Bool) {
        self.hudVisible = hudVisible
        super.init()
        setupPanel()
    }

    private func setupPanel() {
        let width: CGFloat = 220
        let height = Self.pillHeight
        let screenFrame = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let x = screenFrame.origin.x + (screenFrame.width - width) / 2.0
        let y = screenFrame.origin.y + 96.0

        let style: NSWindow.StyleMask = [.borderless, .nonactivatingPanel]
        let panel = NSPanel(
            contentRect: NSRect(x: x, y: y, width: width, height: height),
            styleMask: style,
            backing: .buffered,
            defer: false
        )
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

        let content = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        content.wantsLayer = true
        if let layer = content.layer {
            layer.backgroundColor = NSColor(calibratedWhite: 0.08, alpha: 0.88).cgColor
            layer.cornerRadius = height / 2.0
            layer.borderWidth = 1.0
            layer.borderColor = NSColor(calibratedWhite: 1.0, alpha: 0.16).cgColor
        }
        panel.contentView = content

        let label = NSTextField(labelWithString: "")
        label.frame = NSRect(x: 12, y: (height - 24) / 2.0, width: width - 24, height: 24)
        label.alignment = .center
        label.textColor = .white
        label.font = NSFont.monospacedDigitSystemFont(ofSize: 15, weight: .medium)
        content.addSubview(label)

        let barColor = NSColor(calibratedRed: 1.0, green: 0.38, blue: 0.38, alpha: 0.95).cgColor
        var bars: [CALayer] = []
        for i in 0..<Self.waveBarCount {
            let bar = CALayer()
            let bx = 18.0 + CGFloat(i) * (Self.waveBarWidth + Self.waveBarGap)
            let by = (height - Self.waveBarMinH) / 2.0
            bar.frame = CGRect(x: bx, y: by, width: Self.waveBarWidth, height: Self.waveBarMinH)
            bar.cornerRadius = Self.waveBarWidth / 2.0
            bar.backgroundColor = barColor
            bar.isHidden = true
            content.layer?.addSublayer(bar)
            bars.append(bar)
        }

        self.panel = panel
        self.label = label
        self.waveBars = bars
    }

    func setupStatusBar(callbacks: MenuCallbacks, getAudioLevel: @escaping () -> Float) {
        self.callbacks = callbacks
        self.getAudioLevel = getAudioLevel

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "🎙"
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        self.statusItem = item
    }

    func setHUDVisible(_ visible: Bool) {
        hudVisible = visible
        if !visible {
            hide()
        }
    }

    func hide() {
        hideToken += 1
        panel.orderOut(nil)
    }

    func setMenuBarTitle(_ title: String) {
        statusItem?.button?.title = title
    }

    func showMessage(_ text: String, autoHideAfter delay: TimeInterval? = nil, showWaveform: Bool = false) {
        hideToken += 1
        let token = hideToken

        guard hudVisible else { return }

        label.stringValue = text
        let textWidth = (text as NSString).size(withAttributes: [.font: label.font as Any]).width
        let waveWidth = CGFloat(Self.waveBarCount) * Self.waveBarWidth
            + CGFloat(Self.waveBarCount - 1) * Self.waveBarGap

        let paddingH: CGFloat = 20
        let totalWidth: CGFloat
        if showWaveform {
            totalWidth = max(190, min(380, 18 + waveWidth + 12 + textWidth + paddingH))
            label.alignment = .left
            label.frame = NSRect(
                x: 18 + waveWidth + 10,
                y: (Self.pillHeight - 24) / 2.0,
                width: totalWidth - (18 + waveWidth + 10) - 14,
                height: 24
            )
        } else {
            totalWidth = max(180, min(420, textWidth + paddingH * 2))
            label.alignment = .center
            label.frame = NSRect(x: 12, y: (Self.pillHeight - 24) / 2.0, width: totalWidth - 24, height: 24)
        }

        for bar in waveBars {
            bar.isHidden = !showWaveform
        }

        let screen = NSScreen.main ?? NSScreen.screens.first
        let screenFrame = screen?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let x = screenFrame.origin.x + (screenFrame.width - totalWidth) / 2.0
        let y = screenFrame.origin.y + 96.0
        panel.setFrame(NSRect(x: x, y: y, width: totalWidth, height: Self.pillHeight), display: true)
        panel.contentView?.frame = NSRect(x: 0, y: 0, width: totalWidth, height: Self.pillHeight)
        panel.orderFrontRegardless()

        if let delay {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.hideToken == token else { return }
                self.panel.orderOut(nil)
            }
        }
    }

    func startRecordingIndicator() {
        recordingSince = Date()
        waveHistory = Array(repeating: 0, count: Self.waveBarCount)
        setMenuBarTitle("🔴")
        showMessage("录音中 0.0s", showWaveform: true)

        waveTimer?.invalidate()
        waveTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tickRecordingUI()
            }
        }
    }

    func stopRecordingIndicator() {
        waveTimer?.invalidate()
        waveTimer = nil
        recordingSince = nil
    }

    private func tickRecordingUI() {
        guard let since = recordingSince else { return }
        let elapsed = Date().timeIntervalSince(since)
        label.stringValue = String(format: "录音中 %.1fs", elapsed)

        let rawLevel = CGFloat(getAudioLevel?() ?? 0)
        waveHistory.removeFirst()
        waveHistory.append(rawLevel)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for i in 0..<Self.waveBarCount {
            let scaled = waveHistory[i] * Self.waveProfile[i]
            let h = Self.waveBarMinH + (Self.waveBarMaxH - Self.waveBarMinH) * scaled
            let bx = 18.0 + CGFloat(i) * (Self.waveBarWidth + Self.waveBarGap)
            let by = (Self.pillHeight - h) / 2.0
            waveBars[i].frame = CGRect(x: bx, y: by, width: Self.waveBarWidth, height: h)
        }
        CATransaction.commit()
    }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let callbacks else { return }
        let snap = callbacks.getSnapshot()

        let header = NSMenuItem(title: "SayIt · \(snap.modelStatus)", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        let toggleTitle = snap.sessionActive ? "⏹ 停止录音" : "🎙 开始录音"
        let toggleItem = NSMenuItem(title: toggleTitle, action: #selector(handleToggleRecord), keyEquivalent: "")
        toggleItem.target = self
        menu.addItem(toggleItem)

        menu.addItem(.separator())

        let model17B = NSMenuItem(
            title: "模型: \(ASRModelPreset.large17B.displayName)",
            action: #selector(handleSelectModel17B),
            keyEquivalent: ""
        )
        model17B.state = snap.activeModel == .large17B ? .on : .off
        model17B.target = self
        menu.addItem(model17B)

        let model06B = NSMenuItem(
            title: "模型: \(ASRModelPreset.small06B.displayName)",
            action: #selector(handleSelectModel06B),
            keyEquivalent: ""
        )
        model06B.state = snap.activeModel == .small06B ? .on : .off
        model06B.target = self
        menu.addItem(model06B)

        let refinerItem = NSMenuItem(title: "文本精修: \(snap.refinerStatus)", action: nil, keyEquivalent: "")
        let refinerSubmenu = NSMenu()
        for preset in RefinerModelPreset.allCases {
            let item = NSMenuItem(
                title: preset.displayName,
                action: #selector(handleSelectRefiner(_:)),
                keyEquivalent: ""
            )
            item.representedObject = preset.rawValue
            item.state = snap.activeRefiner == preset ? .on : .off
            item.target = self
            refinerSubmenu.addItem(item)
        }
        refinerSubmenu.addItem(.separator())
        if snap.refinerFailed {
            let retryItem = NSMenuItem(
                title: "重试下载精修模型",
                action: #selector(handleRetryRefiner),
                keyEquivalent: ""
            )
            retryItem.target = self
            refinerSubmenu.addItem(retryItem)
        }
        let mirrorItem = NSMenuItem(
            title: "下载使用国内镜像 (hf-mirror.com)",
            action: #selector(handleToggleMirror),
            keyEquivalent: ""
        )
        mirrorItem.state = snap.useHFMirror ? .on : .off
        mirrorItem.target = self
        refinerSubmenu.addItem(mirrorItem)
        refinerItem.submenu = refinerSubmenu
        menu.addItem(refinerItem)

        if snap.lastRawTranscript != nil {
            let copyRawItem = NSMenuItem(
                title: "复制上次原始转写",
                action: #selector(handleCopyLastRawTranscript),
                keyEquivalent: ""
            )
            copyRawItem.target = self
            menu.addItem(copyRawItem)
        }

        menu.addItem(.separator())

        let hkHeader = NSMenuItem(title: "快捷键: \(snap.hotkeysDisplay)", action: nil, keyEquivalent: "")
        hkHeader.isEnabled = false
        menu.addItem(hkHeader)

        let hk1 = NSMenuItem(title: "录制主快捷键 (\(snap.hotkey1))...", action: #selector(handleRecordHotkey1), keyEquivalent: "")
        hk1.target = self
        menu.addItem(hk1)

        let hk2Label = snap.hotkey2.isEmpty ? "未设置" : snap.hotkey2
        let hk2 = NSMenuItem(title: "录制副快捷键 (\(hk2Label))...", action: #selector(handleRecordHotkey2), keyEquivalent: "")
        hk2.target = self
        menu.addItem(hk2)

        menu.addItem(.separator())

        let hudItem = NSMenuItem(title: "显示悬浮胶囊", action: #selector(handleToggleHUD), keyEquivalent: "")
        hudItem.state = snap.hudVisible ? .on : .off
        hudItem.target = self
        menu.addItem(hudItem)

        let soundItem = NSMenuItem(title: "提示音", action: #selector(handleToggleSound), keyEquivalent: "")
        soundItem.state = snap.soundEnabled ? .on : .off
        soundItem.target = self
        menu.addItem(soundItem)

        let clipItem = NSMenuItem(title: "粘贴后恢复剪贴板", action: #selector(handleToggleRestoreClipboard), keyEquivalent: "")
        clipItem.state = snap.restoreClipboard ? .on : .off
        clipItem.target = self
        menu.addItem(clipItem)

        let loginItem = NSMenuItem(title: "开机自动启动", action: #selector(handleToggleLaunchAtLogin), keyEquivalent: "")
        loginItem.state = snap.launchAtLogin ? .on : .off
        loginItem.target = self
        menu.addItem(loginItem)

        menu.addItem(.separator())

        let editDict = NSMenuItem(title: "编辑热词 (已启用 \(snap.dictCount) 个)...", action: #selector(handleEditDict), keyEquivalent: "")
        editDict.target = self
        menu.addItem(editDict)

        let reloadDict = NSMenuItem(title: "重新加载热词", action: #selector(handleReloadDict), keyEquivalent: "")
        reloadDict.target = self
        menu.addItem(reloadDict)

        let permItem = NSMenuItem(title: "权限与模型设置...", action: #selector(handleOpenPermissions), keyEquivalent: "")
        permItem.target = self
        menu.addItem(permItem)

        let versionItem = NSMenuItem(
            title: "版本 v\(snap.appVersion) · GitHub ↗",
            action: #selector(handleOpenGitHub),
            keyEquivalent: ""
        )
        versionItem.target = self
        menu.addItem(versionItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 SayIt", action: #selector(handleQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func handleToggleRecord() { callbacks?.onToggleRecord() }
    @objc private func handleSelectModel17B() { callbacks?.onSelectModel(.large17B) }
    @objc private func handleSelectModel06B() { callbacks?.onSelectModel(.small06B) }
    @objc private func handleSelectRefiner(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let preset = RefinerModelPreset(rawValue: raw) else { return }
        callbacks?.onSelectRefiner(preset)
    }
    @objc private func handleRetryRefiner() { callbacks?.onRetryRefiner() }
    @objc private func handleToggleMirror() { callbacks?.onToggleMirror() }
    @objc private func handleCopyLastRawTranscript() { callbacks?.onCopyLastRawTranscript() }
    @objc private func handleToggleHUD() { callbacks?.onToggleHUD() }
    @objc private func handleToggleSound() { callbacks?.onToggleSound() }
    @objc private func handleToggleRestoreClipboard() { callbacks?.onToggleRestoreClipboard() }
    @objc private func handleToggleLaunchAtLogin() { callbacks?.onToggleLaunchAtLogin() }
    @objc private func handleRecordHotkey1() { callbacks?.onRecordHotkey(1) }
    @objc private func handleRecordHotkey2() { callbacks?.onRecordHotkey(2) }
    @objc private func handleEditDict() { callbacks?.onEditDict() }
    @objc private func handleReloadDict() { callbacks?.onReloadDict() }
    @objc private func handleOpenPermissions() { callbacks?.onOpenPermissions() }
    @objc private func handleOpenGitHub() { callbacks?.onOpenGitHub() }
    @objc private func handleQuit() { callbacks?.onQuit() }
}
