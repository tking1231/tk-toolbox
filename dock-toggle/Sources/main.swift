import Cocoa
import ApplicationServices

private let kShowStatusWindowNotification = Notification.Name("com.local.docktoggle.showStatusWindow")
private let isBackgroundLaunch = CommandLine.arguments.contains("--background")

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let clickManager = DockClickManager()
    private var permissionTimer: Timer?
    private var showPanelObserver: NSObjectProtocol?
    private var isPausedByUser = false

    private lazy var statusWindowController: StatusWindowController = {
        StatusWindowController(
            statusProvider: { [weak self] in
                guard let self else {
                    return DockToggleStatusSnapshot(
                        isListening: false,
                        isPausedByUser: false,
                        isAccessibilityTrusted: false
                    )
                }
                return DockToggleStatusSnapshot(
                    isListening: self.clickManager.isRunning,
                    isPausedByUser: self.isPausedByUser,
                    isAccessibilityTrusted: AXIsProcessTrusted()
                )
            },
            onTogglePause: { [weak self] in
                self?.togglePauseState()
            },
            onRestartListener: { [weak self] in
                self?.restartListener()
            },
            onQuitApp: {
                NSLog("[DockToggle] 用户从控制面板退出应用")
                NSApp.terminate(nil)
            }
        )
    }()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        registerShowPanelObserver()
        checkInitialPermissions()

        if !isBackgroundLaunch {
            showStatusPanel()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        permissionTimer?.invalidate()
        permissionTimer = nil
        if let observer = showPanelObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            showPanelObserver = nil
        }
        clickManager.stop()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showStatusPanel()
        return true
    }

    private func registerShowPanelObserver() {
        showPanelObserver = DistributedNotificationCenter.default().addObserver(
            forName: kShowStatusWindowNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.showStatusPanel()
        }
    }

    private func showStatusPanel() {
        NSLog("[DockToggle] 显示状态控制面板")
        statusWindowController.showPanel()
    }

    private func togglePauseState() {
        if isPausedByUser {
            isPausedByUser = false
            if AXIsProcessTrusted() {
                _ = clickManager.start()
                NSLog("[DockToggle] 用户已恢复监听")
            }
        } else {
            isPausedByUser = true
            clickManager.stop()
            NSLog("[DockToggle] 用户已暂停监听")
        }
        statusWindowController.refreshIfVisible()
    }

    private func restartListener() {
        clickManager.stop()
        isPausedByUser = false
        if AXIsProcessTrusted() {
            _ = clickManager.start()
            NSLog("[DockToggle] 用户重启了 Dock 点击监听")
        }
        statusWindowController.refreshIfVisible()
    }

    private func checkInitialPermissions() {
        if AXIsProcessTrusted() {
            if !isPausedByUser {
                _ = clickManager.start()
            }
            NSLog("[DockToggle] 启动完成，已获得设备控制权限，后台静默运行中（Cmd+H 模式）")
            return
        }

        NSLog("[DockToggle] 启动完成，等待「设备控制和数据访问」权限...")
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)

        permissionTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            if AXIsProcessTrusted() {
                self.permissionTimer?.invalidate()
                self.permissionTimer = nil
                if !self.isPausedByUser {
                    _ = self.clickManager.start()
                }
                self.statusWindowController.refreshIfVisible()
                NSLog("[DockToggle] 已获得设备控制权限，开始监听 Dock 点击")
            }
        }
    }
}

private func ensureSingleInstance(shouldNotifyExisting: Bool) {
    let bundleID = Bundle.main.bundleIdentifier ?? "com.local.docktoggle"
    let currentPid = ProcessInfo.processInfo.processIdentifier
    let otherInstances = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        .filter { $0.processIdentifier != currentPid }
    if !otherInstances.isEmpty {
        if shouldNotifyExisting {
            DistributedNotificationCenter.default().postNotificationName(
                kShowStatusWindowNotification,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        exit(0)
    }
}

ensureSingleInstance(shouldNotifyExisting: !isBackgroundLaunch)
let app = NSApplication.shared
let appDelegate = AppDelegate()
app.delegate = appDelegate
app.run()
