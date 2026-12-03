import Cocoa
import ApplicationServices

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let clickManager = DockClickManager()
    private var permissionTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        checkInitialPermissions()
    }

    func applicationWillTerminate(_ notification: Notification) {
        permissionTimer?.invalidate()
        permissionTimer = nil
        clickManager.stop()
    }

    private func checkInitialPermissions() {
        if AXIsProcessTrusted() {
            _ = clickManager.start()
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
                _ = self.clickManager.start()
                NSLog("[DockToggle] 已获得设备控制权限，开始监听 Dock 点击")
            }
        }
    }
}

private func ensureSingleInstance() {
    let bundleID = Bundle.main.bundleIdentifier ?? "com.local.docktoggle"
    let currentPid = ProcessInfo.processInfo.processIdentifier
    let otherInstances = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        .filter { $0.processIdentifier != currentPid }
    if !otherInstances.isEmpty {
        exit(0)
    }
}

ensureSingleInstance()
let app = NSApplication.shared
let appDelegate = AppDelegate()
app.delegate = appDelegate
app.run()
