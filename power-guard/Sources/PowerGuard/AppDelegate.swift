import Cocoa
import Combine
import CoreGraphics
import SwiftUI

/// 核心状态调度器：驱动 3 秒一次的后台轻量采样、更新菜单栏状态、弹出告警与协调进程终止
final class MonitorCoordinator: ObservableObject {
    @Published var powerSnapshot: SystemPowerSnapshot = .empty
    @Published var powerAverages: PowerAverages = .empty
    @Published var batteryUsage: BatteryUsageSummary = .empty
    @Published var topApps: [AppGroupMetrics] = []
    @Published var selectedRankPeriod: PowerRankPeriod = .realtime
    @Published var periodRankedApps: [AppEnergyRankItem] = []
    @Published var periodActiveSeconds: TimeInterval = 0
    @Published var recentAlerts: [AnomalyAlert] = []
    @Published var hasActiveWarning: Bool = false

    let settings = MonitorSettings.shared
    private let smcReader = SMCReader()
    private let historyStore = PowerHistoryStore()
    private let processSampler = ProcessSampler()
    private let anomalyEngine = AnomalyEngine()

    private let sampleQueue = DispatchQueue(label: "com.local.PowerGuard.sampler", qos: .utility)
    private var timer: Timer?
    private var tickCounter: Int = 0
    var isPopoverOpen: Bool = false
    private var activeControllers: [UUID: AlertWindowController] = [:]
    private var settingsWindow: NSWindow?
    private var cancellables = Set<AnyCancellable>()
    private var mainThreadIconCache: [String: NSImage] = [:]
    private var lastProcessScanDate: Date = .distantPast

    var onMenuBarUpdate: ((SystemPowerSnapshot, Bool, Bool) -> Void)?

    init() {
        // 设置变更时立即刷新顶部菜单栏显示
        Publishers.CombineLatest4(
            settings.$isMonitoringEnabled,
            settings.$menuBarShowWatts,
            settings.$menuBarShowFans,
            settings.$menuBarHideIdleFans
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _, _, _, _ in
            guard let self = self else { return }
            self.notifyMenuBar()
        }
        .store(in: &cancellables)
    }

    func start() {
        // 立即采样一次建立基准，再按 3 秒周期刷新硬件读数
        performSample(forceProcessScan: true)
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            self?.performSample(forceProcessScan: false)
        }
        timer?.tolerance = 0.5
    }

    func refreshNow() {
        performSample(forceProcessScan: true)
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        sampleQueue.sync {
            self.historyStore.flushSync()
        }
    }

    func flushHistoryNow() {
        sampleQueue.async { [weak self] in
            self?.historyStore.flushSync()
        }
    }

    func handleSystemWillSleep() {
        // 同步记下合盖休眠瞬间的电量并立刻落盘（必须同步，避免系统挂起中断异步写入）
        sampleQueue.sync {
            let hw = self.smcReader.sample()
            self.historyStore.markSystemWillSleep(
                batteryPercent: hw.batteryPercent,
                isOnACPower: hw.isOnACPower,
                at: hw.timestamp
            )
        }
    }

    func handleSystemDidWake() {
        // 开盖/亮屏后延迟 0.8 秒采一次最新传感器读数，避免屏幕与电池状态尚未就绪
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            self?.performSample(forceProcessScan: false)
        }
    }

    func observingDuration(for groupKey: String) -> TimeInterval? {
        anomalyEngine.observingDuration(for: groupKey)
    }

    private func performSample(forceProcessScan: Bool = false) {
        tickCounter &+= 1
        // 硬件 SMC 每 3 秒刷新；面板关闭时进程全量扫描每 6 秒（2 tick）执行一次，大幅降低静默 CPU 占用
        let shouldScanProcesses = forceProcessScan || isPopoverOpen || tickCounter <= 2 || (tickCounter % 2 == 0)
        let settingsSnapshot = self.settings
        let currentPeriod = self.selectedRankPeriod
        let popoverVisible = self.isPopoverOpen

        // 在主线程抓取轻量的运行中 App 快照，绝不在后台线程触碰 NSWorkspace / NSImage
        let runningAppsSnapshot: [RunningAppBrief] = shouldScanProcesses
            ? NSWorkspace.shared.runningApplications.map { app in
                RunningAppBrief(
                    pid: app.processIdentifier,
                    bundleID: app.bundleIdentifier,
                    localizedName: app.localizedName,
                    bundlePath: app.bundleURL?.path,
                    executablePath: app.executableURL?.path,
                    isActive: app.isActive
                )
            }
            : []

        sampleQueue.async { [weak self] in
            guard let self = self else { return }
            let hw = self.smcReader.sample()
            let avg = self.historyStore.record(watts: hw.systemWatts, at: hw.timestamp)
            let displayAsleep = CGDisplayIsAsleep(CGMainDisplayID()) != 0
            let usage = self.historyStore.recordBatterySample(
                watts: hw.systemWatts,
                batteryPercent: hw.batteryPercent,
                isOnACPower: hw.isOnACPower,
                isDisplayAsleep: displayAsleep,
                at: hw.timestamp
            )
            var groups: [AppGroupMetrics]? = shouldScanProcesses
                ? self.processSampler.sample(settings: settingsSnapshot, runningApps: runningAppsSnapshot)
                : nil

            if var sampledGroups = groups, !sampledGroups.isEmpty {
                self.historyStore.attributeSystemPower(groups: &sampledGroups, systemWatts: hw.systemWatts)
                self.historyStore.recordApps(sampledGroups, at: hw.timestamp)
                groups = sampledGroups
            }

            // 仅在弹窗打开且用户选中历史时间窗时才汇总排行，平时零额外计算
            let periodResult: (items: [AppEnergyRankItem], activeSeconds: TimeInterval)? =
                (popoverVisible && currentPeriod != .realtime)
                ? self.historyStore.topAppEnergy(for: currentPeriod, at: hw.timestamp, limit: 12)
                : nil

            DispatchQueue.main.async {
                self.powerSnapshot = hw
                self.powerAverages = avg
                self.batteryUsage = usage
                if var groups = groups {
                    self.lastProcessScanDate = Date()
                    // 仅在主线程解析并缓存前 16 名及告警所需的应用图标
                    for i in 0..<groups.count {
                        if let path = groups[i].iconPath,
                           (i < 16 || groups[i].watts >= 0.5 || groups[i].estimatedSystemWatts >= 3.0 || groups[i].gpuPercent >= 15 || groups[i].isPreventingSleep) {
                            groups[i].icon = self.cachedMainThreadIcon(forPath: path)
                        }
                    }
                    self.topApps = groups
                    let newAlerts = self.anomalyEngine.evaluate(groups: groups, settings: settingsSnapshot)
                    for alert in newAlerts {
                        self.presentAlert(alert)
                    }
                    self.hasActiveWarning = !self.activeControllers.isEmpty
                }
                if var ranked = periodResult, self.selectedRankPeriod == currentPeriod {
                    for i in 0..<ranked.items.count {
                        if let path = ranked.items[i].iconPath {
                            ranked.items[i].icon = self.cachedMainThreadIcon(forPath: path)
                        }
                    }
                    self.periodRankedApps = ranked.items
                    self.periodActiveSeconds = ranked.activeSeconds
                }
                self.notifyMenuBar()
            }
        }
    }

    /// 点击平均功耗卡片时切换排行时段（再次点击同一时段则切回实时模式）
    func toggleRankPeriod(_ period: PowerRankPeriod) {
        let next: PowerRankPeriod = (selectedRankPeriod == period) ? .realtime : period
        selectRankPeriod(next)
    }

    func selectRankPeriod(_ period: PowerRankPeriod) {
        selectedRankPeriod = period
        if period == .realtime {
            return
        }
        sampleQueue.async { [weak self] in
            guard let self = self else { return }
            let result = self.historyStore.topAppEnergy(for: period, at: Date(), limit: 12)
            DispatchQueue.main.async {
                guard self.selectedRankPeriod == period else { return }
                var items = result.items
                for i in 0..<items.count {
                    if let path = items[i].iconPath {
                        items[i].icon = self.cachedMainThreadIcon(forPath: path)
                    }
                }
                self.periodRankedApps = items
                self.periodActiveSeconds = result.activeSeconds
            }
        }
    }

    private func cachedMainThreadIcon(forPath path: String) -> NSImage {
        if let cached = mainThreadIconCache[path] {
            return cached
        }
        let img = NSWorkspace.shared.icon(forFile: path)
        img.size = NSSize(width: 24, height: 24)
        mainThreadIconCache[path] = img
        return img
    }

    func refreshIfStale() {
        if Date().timeIntervalSince(lastProcessScanDate) >= 2.5 {
            performSample(forceProcessScan: true)
        }
    }

    private func notifyMenuBar() {
        onMenuBarUpdate?(powerSnapshot, settings.isMonitoringEnabled, hasActiveWarning)
    }

    // MARK: - 弹窗展示与响应

    func presentAlert(_ alert: AnomalyAlert) {
        recentAlerts.insert(alert, at: 0)
        if recentAlerts.count > 20 {
            recentAlerts.removeLast(recentAlerts.count - 20)
        }

        let controller = AlertWindowController(
            alert: alert,
            onAction: { [weak self] action, statusCallback in
                guard let self = self else { return }
                self.handleAlertAction(alert: alert, action: action, statusCallback: statusCallback)
            },
            onDidClose: { [weak self] in
                guard let self = self else { return }
                self.activeControllers.removeValue(forKey: alert.id)
                self.hasActiveWarning = !self.activeControllers.isEmpty
                self.notifyMenuBar()
            }
        )
        activeControllers[alert.id] = controller
        hasActiveWarning = true
        notifyMenuBar()
        controller.show()
    }

    private func handleAlertAction(
        alert: AnomalyAlert,
        action: AlertAction,
        statusCallback: @escaping (String) -> Void
    ) {
        let markResolved: (String) -> Void = { [weak self] resolutionLabel in
            guard let self = self else { return }
            if let idx = self.recentAlerts.firstIndex(where: { $0.id == alert.id }) {
                self.recentAlerts[idx].resolution = resolutionLabel
            }
        }

        switch action {
        case .terminate:
            if alert.isSimulated {
                anomalyEngine.markAlertDismissed(groupKey: alert.app.id, snoozeMinutes: 0)
                markResolved("模拟停止成功")
                statusCallback("模拟模式：已演示停止流程（未关闭任何真实进程）。")
                return
            }
            ProcessTerminator.terminate(group: alert.app) { [weak self] report in
                self?.anomalyEngine.markAlertDismissed(groupKey: alert.app.id, snoozeMinutes: report.success ? 2 : 10)
                markResolved(report.success ? "已停止" : "部分未退")
                statusCallback(report.message)
                // 稍后刷新列表
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    self?.performSample(forceProcessScan: true)
                }
            }

        case .snoozeOneHour:
            anomalyEngine.markAlertDismissed(groupKey: alert.app.id, snoozeMinutes: 60)
            markResolved("忽略 1 小时")
            statusCallback("已静默「\(alert.app.displayName)」1 小时。")

        case .whitelist:
            if !alert.isSimulated {
                settings.addWhitelist(alert.app.displayName)
            }
            anomalyEngine.markAlertDismissed(groupKey: alert.app.id, snoozeMinutes: 0)
            markResolved("已加白名单")
            statusCallback(alert.isSimulated
                           ? "模拟模式：实际使用时会将其永久加入白名单。"
                           : "已将「\(alert.app.displayName)」永久加入白名单。")

        case .dismiss:
            anomalyEngine.markAlertDismissed(groupKey: alert.app.id, snoozeMinutes: 15)
            markResolved("已关闭")
        }
    }

    func terminateApp(_ app: AppGroupMetrics, completion: @escaping (String) -> Void) {
        ProcessTerminator.terminate(group: app) { [weak self] report in
            completion(report.message)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                self?.performSample(forceProcessScan: true)
            }
        }
    }

    /// 供用户一键预览告警弹窗效果（安全模拟，不会终止任何真实软件）
    func triggerSimulatedAlert() {
        let mockApp = AppGroupMetrics(
            id: "simulated:demo-app",
            displayName: "示例后台应用（模拟演示）",
            bundleID: "com.example.demoapp",
            executablePath: "/Applications/DemoApp.app",
            rootPID: 99999,
            pids: [99999, 99998, 99997],
            watts: 4.35,
            estimatedSystemWatts: 11.80,
            cpuPercent: 62.0,
            gpuPercent: 21.0,
            idleWakeupsPerSec: 218.0,
            intrWakeupsPerSec: 1840.0,
            diskMBPerSec: 0.4,
            isPreventingSleep: true,
            assertionNames: ["Simulated background activity"],
            isFrontmost: false,
            hasVisibleWindow: false,
            isWhitelisted: false,
            isSystemProtected: false,
            iconPath: nil,
            icon: NSApp.applicationIconImage
        )
        let alert = AnomalyAlert(
            createdAt: Date(),
            app: mockApp,
            reasons: [.highPower, .wakeupStorm],
            sustainedSeconds: 240,
            detailSummary: "示例后台应用（含 3 个关联进程）在后台无可见窗口的情况下，已持续消耗 4.35 W 达 4 分钟，并伴随高频唤醒（218 次/秒）。",
            isSimulated: true,
            resolution: nil
        )
        presentAlert(alert)
    }

    // MARK: - 偏好设置窗口

    func openSettings() {
        if let win = settingsWindow {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let rootView = SettingsView(coordinator: self, settings: settings)
        let hosting = NSHostingController(rootView: rootView)
        let win = NSWindow(contentViewController: hosting)
        win.title = "PowerGuard 偏好设置"
        win.styleMask = [.titled, .closable, .miniaturizable]
        win.isReleasedWhenClosed = false
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.settingsWindow = win
    }
}

// MARK: - AppDelegate

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private let coordinator = MonitorCoordinator()
    private var eventMonitor: Any?
    private var sigTermSource: DispatchSourceSignal?
    private var workspaceObservers: [NSObjectProtocol] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 设为纯菜单栏附件应用（不占 Dock 图标）
        NSApp.setActivationPolicy(.accessory)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.action = #selector(togglePopover(_:))
            button.target = self
            button.imagePosition = .imageLeading
            button.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            updateStatusButton(snapshot: .empty, monitoring: true, warning: false)
        }

        let contentView = MenuBarView(coordinator: coordinator, settings: coordinator.settings)
        let hostingController = NSHostingController(rootView: contentView)
        // 彻底禁用 SwiftUI 动态反向撑缩 Popover 窗口，杜绝 hover / 滚动引发的布局震荡死循环
        hostingController.sizingOptions = []
        popover = NSPopover()
        popover.contentSize = NSSize(width: 376, height: 520)
        popover.behavior = .transient
        popover.delegate = self
        popover.contentViewController = hostingController

        coordinator.onMenuBarUpdate = { [weak self] snapshot, monitoring, warning in
            self?.updateStatusButton(snapshot: snapshot, monitoring: monitoring, warning: warning)
        }

        coordinator.start()

        // 接管 SIGTERM 信号，确保任何外部重启命令都会正常走 applicationWillTerminate 完成数据落盘
        signal(SIGTERM, SIG_IGN)
        let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSource.setEventHandler {
            NSApp.terminate(nil)
        }
        termSource.resume()
        sigTermSource = termSource

        // 休眠、唤醒、亮屏与关机事件监听（零轮询，事件驱动追踪合盖掉电与本次使用）
        let wsCenter = NSWorkspace.shared.notificationCenter
        let sleepObs = wsCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.coordinator.handleSystemWillSleep()
        }
        let wakeObs = wsCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.coordinator.handleSystemDidWake()
        }
        let screenWakeObs = wsCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.coordinator.handleSystemDidWake()
        }
        let powerOffObs = wsCenter.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main) { [weak self] _ in
            self?.coordinator.flushHistoryNow()
        }
        workspaceObservers = [sleepObs, wakeObs, screenWakeObs, powerOffObs]

        // 点击面板外部自动收起
        eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            if let pop = self?.popover, pop.isShown {
                pop.performClose(nil)
                self?.coordinator.isPopoverOpen = false
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        coordinator.stop()
        if let mon = eventMonitor {
            NSEvent.removeMonitor(mon)
        }
        sigTermSource?.cancel()
        sigTermSource = nil
        let wsCenter = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers {
            wsCenter.removeObserver(obs)
        }
        workspaceObservers.removeAll()
    }

    func popoverDidClose(_ notification: Notification) {
        coordinator.isPopoverOpen = false
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(sender)
            coordinator.isPopoverOpen = false
        } else {
            coordinator.isPopoverOpen = true
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
            coordinator.refreshIfStale()
            if coordinator.selectedRankPeriod != .realtime {
                coordinator.selectRankPeriod(coordinator.selectedRankPeriod)
            }
        }
    }

    private func updateStatusButton(snapshot: SystemPowerSnapshot, monitoring: Bool, warning: Bool) {
        guard let button = statusItem.button else { return }
        let settings = coordinator.settings

        let symbolName: String
        if !monitoring {
            symbolName = "bolt.slash"
        } else if warning {
            symbolName = "bolt.trianglebadge.exclamationmark.fill"
        } else {
            symbolName = "bolt.fill"
        }

        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "PowerGuard") {
            let config = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .semibold)
            let styled = img.withSymbolConfiguration(config) ?? img
            if warning && monitoring {
                styled.isTemplate = false
                button.contentTintColor = .systemOrange
            } else {
                styled.isTemplate = true
                button.contentTintColor = nil
            }
            button.image = styled
        }

        var parts: [String] = []
        if settings.menuBarShowWatts {
            if snapshot.systemWatts > 0.05 {
                parts.append(String(format: "%.1fW", snapshot.systemWatts))
            } else {
                parts.append("--W")
            }
        }

        if settings.menuBarShowFans && !snapshot.fans.isEmpty {
            let rpm = Int(round(snapshot.maxFanRPM))
            if rpm >= 100 || !settings.menuBarHideIdleFans {
                parts.append("\(rpm)rpm")
            }
        }

        if parts.isEmpty {
            button.title = ""
        } else {
            button.title = " " + parts.joined(separator: " ")
        }
    }
}
