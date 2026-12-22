import Cocoa

/// 面板展示所需的实时状态快照
struct DockToggleStatusSnapshot {
    let isListening: Bool
    let isPausedByUser: Bool
    let isAccessibilityTrusted: Bool
}

/// 支持 Esc 与 Cmd+W 快捷关闭的轻量控制面板窗口
private final class ClosablePanel: NSPanel {
    override func cancelOperation(_ sender: Any?) {
        close()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "w" {
            close()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// 双击 DockToggle.app 时弹出的极简状态控制面板；关闭后仅隐藏窗口，不退出后台服务
final class StatusWindowController: NSWindowController, NSWindowDelegate {
    private let launchAgentLabel = "com.local.docktoggle"
    private var appExecutablePath: String {
        Bundle.main.executablePath
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Applications/DockToggle.app/Contents/MacOS/DockToggle").path
    }

    private var launchAgentPlistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(launchAgentLabel).plist")
    }

    private var logFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/DockToggle.log")
    }

    private let statusProvider: () -> DockToggleStatusSnapshot
    private let onTogglePause: () -> Void
    private let onRestartListener: () -> Void
    private let onQuitApp: () -> Void

    private var hasCenteredOnce = false
    private var refreshTimer: Timer?

    // UI 控件引用
    private var statusDotView = NSView()
    private var statusValueLabel = NSTextField(labelWithString: "")
    private var permissionDotView = NSView()
    private var permissionValueLabel = NSTextField(labelWithString: "")
    private var permissionButton = NSButton(title: "前往系统设置授权", target: nil, action: nil)
    private var launchAtLoginSwitch = NSSwitch()
    private var pauseResumeButton = NSButton(title: "暂停监听", target: nil, action: nil)
    private var restartButton = NSButton(title: "重启监听", target: nil, action: nil)
    private var openLogButton = NSButton(title: "查看日志", target: nil, action: nil)
    private var quitButton = NSButton(title: "彻底退出", target: nil, action: nil)

    init(
        statusProvider: @escaping () -> DockToggleStatusSnapshot,
        onTogglePause: @escaping () -> Void,
        onRestartListener: @escaping () -> Void,
        onQuitApp: @escaping () -> Void
    ) {
        self.statusProvider = statusProvider
        self.onTogglePause = onTogglePause
        self.onRestartListener = onRestartListener
        self.onQuitApp = onQuitApp

        let panel = ClosablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 356, height: 344),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.title = "DockToggle"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true

        super.init(window: panel)
        panel.delegate = self
        setupUI(in: panel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        stopRefreshTimer()
    }

    /// 显示并置顶状态控制面板
    func showPanel() {
        guard let window else { return }
        refreshUI()
        if !hasCenteredOnce {
            window.center()
            hasCenteredOnce = true
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        startRefreshTimer()
    }

    /// 供外部状态变更时即时刷新界面
    func refreshIfVisible() {
        guard window?.isVisible == true else { return }
        refreshUI()
    }

    func windowWillClose(_ notification: Notification) {
        stopRefreshTimer()
    }

    private func startRefreshTimer() {
        stopRefreshTimer()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.refreshUI()
        }
    }

    private func stopRefreshTimer() {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    // MARK: - 界面搭建

    private func setupUI(in panel: NSPanel) {
        let visualEffect = NSVisualEffectView()
        visualEffect.material = .underWindowBackground
        visualEffect.blendingMode = .behindWindow
        visualEffect.state = .active
        visualEffect.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView = visualEffect

        let rootStack = NSStackView()
        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 14
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        visualEffect.addSubview(rootStack)

        NSLayoutConstraint.activate([
            rootStack.topAnchor.constraint(equalTo: visualEffect.topAnchor, constant: 32),
            rootStack.leadingAnchor.constraint(equalTo: visualEffect.leadingAnchor, constant: 20),
            rootStack.trailingAnchor.constraint(equalTo: visualEffect.trailingAnchor, constant: -20),
            rootStack.bottomAnchor.constraint(lessThanOrEqualTo: visualEffect.bottomAnchor, constant: -18)
        ])

        rootStack.addArrangedSubview(buildHeaderView())

        let cardView = buildStatusCard()
        rootStack.addArrangedSubview(cardView)
        cardView.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true

        let actionsView = buildActionButtons()
        rootStack.addArrangedSubview(actionsView)
        actionsView.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true
    }

    private func buildHeaderView() -> NSView {
        let iconView = NSImageView()
        iconView.image = NSApp.applicationIconImage
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 52),
            iconView.heightAnchor.constraint(equalToConstant: 52)
        ])

        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        let titleLabel = NSTextField(labelWithString: "DockToggle")
        titleLabel.font = .systemFont(ofSize: 18, weight: .semibold)
        titleLabel.textColor = .labelColor

        let subtitleLabel = NSTextField(labelWithString: "v\(version) · 程序坞极速切换（Cmd + H）")
        subtitleLabel.font = .systemFont(ofSize: 12)
        subtitleLabel.textColor = .secondaryLabelColor

        let textStack = NSStackView(views: [titleLabel, subtitleLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 3

        let headerStack = NSStackView(views: [iconView, textStack])
        headerStack.orientation = .horizontal
        headerStack.alignment = .centerY
        headerStack.spacing = 12
        return headerStack
    }

    private func buildStatusCard() -> NSView {
        let card = NSView()
        card.wantsLayer = true
        card.layer?.cornerRadius = 10
        card.layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.55).cgColor
        card.layer?.borderWidth = 1
        card.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.4).cgColor
        card.translatesAutoresizingMaskIntoConstraints = false

        statusDotView = makeStatusDot()
        statusValueLabel.font = .systemFont(ofSize: 12.5, weight: .medium)
        let statusRow = makeInfoRow(title: "运行状态", dot: statusDotView, valueLabel: statusValueLabel)

        permissionDotView = makeStatusDot()
        permissionValueLabel.font = .systemFont(ofSize: 12.5, weight: .medium)
        let permissionRow = makeInfoRow(title: "系统权限", dot: permissionDotView, valueLabel: permissionValueLabel)

        permissionButton.bezelStyle = .rounded
        permissionButton.controlSize = .small
        permissionButton.target = self
        permissionButton.action = #selector(openAccessibilitySettings)

        let autoLaunchTitle = NSTextField(labelWithString: "开机自启")
        autoLaunchTitle.font = .systemFont(ofSize: 12.5)
        autoLaunchTitle.textColor = .secondaryLabelColor

        launchAtLoginSwitch.controlSize = .small
        launchAtLoginSwitch.target = self
        launchAtLoginSwitch.action = #selector(toggleLaunchAtLogin(_:))

        let autoLaunchSpacer = NSView()
        let autoLaunchRow = NSStackView(views: [autoLaunchTitle, autoLaunchSpacer, launchAtLoginSwitch])
        autoLaunchRow.orientation = .horizontal
        autoLaunchRow.alignment = .centerY

        let cardStack = NSStackView(views: [
            statusRow,
            makeDivider(),
            permissionRow,
            permissionButton,
            makeDivider(),
            autoLaunchRow
        ])
        cardStack.orientation = .vertical
        cardStack.alignment = .leading
        cardStack.spacing = 10
        cardStack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(cardStack)

        NSLayoutConstraint.activate([
            cardStack.topAnchor.constraint(equalTo: card.topAnchor, constant: 12),
            cardStack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            cardStack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            cardStack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -12),
            statusRow.widthAnchor.constraint(equalTo: cardStack.widthAnchor),
            permissionRow.widthAnchor.constraint(equalTo: cardStack.widthAnchor),
            autoLaunchRow.widthAnchor.constraint(equalTo: cardStack.widthAnchor)
        ])

        return card
    }

    private func buildActionButtons() -> NSView {
        pauseResumeButton.bezelStyle = .rounded
        pauseResumeButton.keyEquivalent = ""
        pauseResumeButton.target = self
        pauseResumeButton.action = #selector(handlePauseResumeClicked)

        restartButton.bezelStyle = .rounded
        restartButton.target = self
        restartButton.action = #selector(handleRestartClicked)

        let primaryRow = NSStackView(views: [pauseResumeButton, restartButton])
        primaryRow.orientation = .horizontal
        primaryRow.distribution = .fillEqually
        primaryRow.spacing = 10

        openLogButton.bezelStyle = .rounded
        openLogButton.target = self
        openLogButton.action = #selector(handleOpenLogClicked)

        quitButton.bezelStyle = .rounded
        quitButton.target = self
        quitButton.action = #selector(handleQuitClicked)
        quitButton.attributedTitle = NSAttributedString(
            string: "彻底退出",
            attributes: [
                .foregroundColor: NSColor.systemRed,
                .font: NSFont.systemFont(ofSize: NSFont.systemFontSize)
            ]
        )

        let secondaryRow = NSStackView(views: [openLogButton, quitButton])
        secondaryRow.orientation = .horizontal
        secondaryRow.distribution = .fillEqually
        secondaryRow.spacing = 10

        let stack = NSStackView(views: [primaryRow, secondaryRow])
        stack.orientation = .vertical
        stack.spacing = 8
        NSLayoutConstraint.activate([
            primaryRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            secondaryRow.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        return stack
    }

    private func makeStatusDot() -> NSView {
        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4.5
        dot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 9),
            dot.heightAnchor.constraint(equalToConstant: 9)
        ])
        return dot
    }

    private func makeInfoRow(title: String, dot: NSView, valueLabel: NSTextField) -> NSStackView {
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 12.5)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)

        let spacer = NSView()
        let rightStack = NSStackView(views: [dot, valueLabel])
        rightStack.orientation = .horizontal
        rightStack.alignment = .centerY
        rightStack.spacing = 6

        let row = NSStackView(views: [titleLabel, spacer, rightStack])
        row.orientation = .horizontal
        row.alignment = .centerY
        return row
    }

    private func makeDivider() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        return box
    }

    // MARK: - 状态刷新

    private func refreshUI() {
        let snapshot = statusProvider()

        if !snapshot.isAccessibilityTrusted {
            statusDotView.layer?.backgroundColor = NSColor.systemRed.cgColor
            statusValueLabel.stringValue = "等待设备控制权限"
        } else if snapshot.isPausedByUser || !snapshot.isListening {
            statusDotView.layer?.backgroundColor = NSColor.systemOrange.cgColor
            statusValueLabel.stringValue = "已暂停监听"
        } else {
            statusDotView.layer?.backgroundColor = NSColor.systemGreen.cgColor
            statusValueLabel.stringValue = "运行中（正在监听程序坞）"
        }

        if snapshot.isAccessibilityTrusted {
            permissionDotView.layer?.backgroundColor = NSColor.systemGreen.cgColor
            permissionValueLabel.stringValue = "设备控制和数据访问：已授权"
            permissionButton.isHidden = true
        } else {
            permissionDotView.layer?.backgroundColor = NSColor.systemRed.cgColor
            permissionValueLabel.stringValue = "设备控制和数据访问：未授权"
            permissionButton.isHidden = false
        }

        pauseResumeButton.title = snapshot.isPausedByUser ? "恢复监听" : "暂停监听"
        pauseResumeButton.isEnabled = snapshot.isAccessibilityTrusted
        restartButton.isEnabled = snapshot.isAccessibilityTrusted
        launchAtLoginSwitch.state = isLaunchAtLoginEnabled() ? .on : .off
    }

    // MARK: - 交互动作

    @objc private func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func toggleLaunchAtLogin(_ sender: NSSwitch) {
        setLaunchAtLogin(enabled: sender.state == .on)
        refreshUI()
    }

    @objc private func handlePauseResumeClicked() {
        onTogglePause()
        refreshUI()
    }

    @objc private func handleRestartClicked() {
        onRestartListener()
        refreshUI()
    }

    @objc private func handleOpenLogClicked() {
        if !FileManager.default.fileExists(atPath: logFileURL.path) {
            FileManager.default.createFile(atPath: logFileURL.path, contents: nil)
        }
        NSWorkspace.shared.open(logFileURL)
    }

    @objc private func handleQuitClicked() {
        onQuitApp()
    }

    // MARK: - LaunchAgent 读写（仅改 RunAtLoad，避免 bootout 误杀当前进程）

    private func isLaunchAtLoginEnabled() -> Bool {
        guard let data = try? Data(contentsOf: launchAgentPlistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            return false
        }
        return (plist["RunAtLoad"] as? Bool) ?? false
    }

    private func setLaunchAtLogin(enabled: Bool) {
        let dirURL = launchAgentPlistURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)

        var plist: [String: Any] = [:]
        if let data = try? Data(contentsOf: launchAgentPlistURL),
           let existing = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] {
            plist = existing
        } else {
            plist = [
                "Label": launchAgentLabel,
                "AssociatedBundleIdentifiers": launchAgentLabel,
                "KeepAlive": ["SuccessfulExit": false],
                "LimitLoadToSessionType": "Aqua",
                "ProcessType": "Interactive",
                "StandardOutPath": logFileURL.path,
                "StandardErrorPath": logFileURL.path
            ]
        }

        plist["ProgramArguments"] = [appExecutablePath, "--background"]
        plist["RunAtLoad"] = enabled

        if let outData = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
            try? outData.write(to: launchAgentPlistURL, options: .atomic)
        }
    }
}
