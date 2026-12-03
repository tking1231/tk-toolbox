import ApplicationServices
import Carbon
import Cocoa
import CoreGraphics
import Darwin
import Foundation

// MARK: - 路径与常量

enum AppPaths {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let supportDir = home.appendingPathComponent("Library/Application Support/FinderWindowGuard", isDirectory: true)
    static let appBundle = supportDir.appendingPathComponent("FinderWindowGuard.app", isDirectory: true)
    static let executableInBundle = appBundle.appendingPathComponent("Contents/MacOS/FinderWindowGuard")
    static let configFile = supportDir.appendingPathComponent("config.json")
    static let stateFile = supportDir.appendingPathComponent("state.json")
    static let lockFile = supportDir.appendingPathComponent("daemon.lock")
    static let pidFile = supportDir.appendingPathComponent("daemon.pid")
    static let logFile = home.appendingPathComponent("Library/Logs/FinderWindowGuard.log")
    static let plistFile = home.appendingPathComponent("Library/LaunchAgents/com.local.FinderWindowGuard.plist")
    static let preferencesDir = home.appendingPathComponent("Library/Preferences", isDirectory: true)
}

enum GuardNotifications {
    static let normalizeNow = NSNotification.Name("com.local.FinderWindowGuard.normalizeNow")
    static let promptAX = NSNotification.Name("com.local.FinderWindowGuard.promptAX")
}

// MARK: - 配置与状态模型

struct Config: Codable, Equatable {
    var finderWidthRatio: Double
    var finderHeightRatio: Double
    var panelWidthRatio: Double
    var panelHeightRatio: Double
    var minWidth: Int
    var minHeight: Int
    var cascadeOffset: Int
    var skipToolbarlessWindows: Bool
    var manageSaveOpenPanels: Bool
    var syncNavPanelDefaults: Bool

    static let defaultConfig = Config(
        finderWidthRatio: 0.7292,
        finderHeightRatio: 0.8429,
        panelWidthRatio: 0.70,
        panelHeightRatio: 0.80,
        minWidth: 900,
        minHeight: 580,
        cascadeOffset: 0,
        skipToolbarlessWindows: true,
        manageSaveOpenPanels: true,
        syncNavPanelDefaults: true
    )

    func clamped() -> Config {
        var c = self
        c.finderWidthRatio = min(max(finderWidthRatio, 0.30), 0.98)
        c.finderHeightRatio = min(max(finderHeightRatio, 0.30), 0.98)
        c.panelWidthRatio = min(max(panelWidthRatio, 0.30), 0.95)
        c.panelHeightRatio = min(max(panelHeightRatio, 0.30), 0.95)
        c.minWidth = max(480, minWidth)
        c.minHeight = max(360, minHeight)
        c.cascadeOffset = min(max(cascadeOffset, 0), 80)
        return c
    }
}

struct RectDTO: Codable, Equatable {
    var x: Int
    var y: Int
    var width: Int
    var height: Int
}

struct ScreenSummaryDTO: Codable {
    var name: String
    var isMain: Bool
    var frame: RectDTO
    var quartzVisibleFrame: RectDTO
    var finderTarget: RectDTO
    var panelTargetSize: [Int]
}

struct FinderWindowDTO: Codable {
    var windowID: Int
    var name: String
    var toolbarVisible: Bool
    var bounds: [Int]
}

struct DaemonState: Codable {
    var pid: Int32
    var updatedAt: Date
    var accessibilityTrusted: Bool
    var finderAutomationStatus: String
    var activeScreenName: String
    var targetFinderBounds: [Int]
    var targetPanelSize: String
    var handledWindowCount: Int
    var lastAction: String
}

struct StatusReport: Codable {
    var daemonRunning: Bool
    var daemonPID: Int32?
    var accessibilityTrusted: Bool
    var finderAutomationStatus: String
    var config: Config
    var activeScreenName: String
    var screens: [ScreenSummaryDTO]
    var openFinderWindows: [FinderWindowDTO]
    var globalSavePanelSize: String?
    var globalOpenPanelSize: String?
    var state: DaemonState?
}

// MARK: - 日志与 JSON 工具

enum JSONCodec {
    static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }

    static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}

final class Logger {
    static let shared = Logger()
    private let queue = DispatchQueue(label: "com.local.FinderWindowGuard.logger")
    private let formatter: DateFormatter
    private let maxLogBytes: UInt64 = 2 * 1024 * 1024

    private init() {
        formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        formatter.locale = Locale(identifier: "en_US_POSIX")
    }

    func log(_ message: String) {
        let ts = formatter.string(from: Date())
        let line = "[\(ts)] \(message)\n"
        queue.async {
            self.writeLine(line)
        }
    }

    func logSync(_ message: String) {
        let ts = formatter.string(from: Date())
        let line = "[\(ts)] \(message)\n"
        queue.sync {
            self.writeLine(line)
        }
    }

    private func writeLine(_ line: String) {
        let fm = FileManager.default
        let logDir = AppPaths.logFile.deletingLastPathComponent()
        try? fm.createDirectory(at: logDir, withIntermediateDirectories: true)

        if let attrs = try? fm.attributesOfItem(atPath: AppPaths.logFile.path),
           let size = attrs[.size] as? UInt64,
           size > maxLogBytes,
           let data = try? Data(contentsOf: AppPaths.logFile) {
            let keepCount = min(data.count, 512 * 1024)
            let tail = data.suffix(keepCount)
            try? tail.write(to: AppPaths.logFile, options: .atomic)
        }

        guard let bytes = line.data(using: .utf8) else { return }
        if fm.fileExists(atPath: AppPaths.logFile.path),
           let handle = try? FileHandle(forWritingTo: AppPaths.logFile) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: bytes)
        } else {
            try? bytes.write(to: AppPaths.logFile, options: .atomic)
        }
    }
}

final class ConfigStore {
    private var cachedConfig: Config = .defaultConfig
    private var lastMTime: Date?

    func ensureDefaultFileExists() {
        let fm = FileManager.default
        try? fm.createDirectory(at: AppPaths.supportDir, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: AppPaths.configFile.path) {
            if let data = try? JSONCodec.encoder().encode(Config.defaultConfig) {
                try? data.write(to: AppPaths.configFile, options: .atomic)
            }
        }
    }

    func current() -> (config: Config, reloaded: Bool) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: AppPaths.configFile.path) else {
            ensureDefaultFileExists()
            cachedConfig = .defaultConfig
            return (cachedConfig, false)
        }

        let attrs = try? fm.attributesOfItem(atPath: AppPaths.configFile.path)
        let mtime = attrs?[.modificationDate] as? Date
        if let lastMTime, let mtime, mtime == lastMTime {
            return (cachedConfig, false)
        }

        if let data = try? Data(contentsOf: AppPaths.configFile),
           let decoded = try? JSONCodec.decoder().decode(Config.self, from: data) {
            let clean = decoded.clamped()
            let changed = (lastMTime != nil && clean != cachedConfig)
            cachedConfig = clean
            lastMTime = mtime
            return (clean, changed)
        }

        lastMTime = mtime
        return (cachedConfig, false)
    }
}

// MARK: - 单例锁

final class ProcessSingletonLock {
    private var fd: Int32 = -1

    func acquire() -> Bool {
        try? FileManager.default.createDirectory(at: AppPaths.supportDir, withIntermediateDirectories: true)
        fd = open(AppPaths.lockFile.path, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { return false }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            close(fd)
            fd = -1
            return false
        }
        ftruncate(fd, 0)
        let pidStr = "\(getpid())\n"
        _ = pidStr.withCString { ptr in
            write(fd, ptr, strlen(ptr))
        }
        try? pidStr.write(to: AppPaths.pidFile, atomically: true, encoding: .utf8)
        return true
    }

    static func runningDaemonPID() -> Int32? {
        let fd = open(AppPaths.lockFile.path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            flock(fd, LOCK_UN)
            return nil
        }
        guard let content = try? String(contentsOf: AppPaths.pidFile, encoding: .utf8),
              let pid = Int32(content.trimmingCharacters(in: .whitespacesAndNewlines)),
              pid > 0 else {
            return nil
        }
        if kill(pid, 0) == 0 {
            return pid
        }
        return nil
    }

    deinit {
        if fd >= 0 {
            flock(fd, LOCK_UN)
            close(fd)
        }
    }
}

// MARK: - 多屏几何与 Quartz 坐标转换

enum ScreenGeometry {
    static func primaryScreenHeight() -> CGFloat {
        // NSScreen.screens[0] 在 macOS 中始终是菜单栏与全局原点所在主屏
        NSScreen.screens.first?.frame.height ?? 1080
    }

    static func activeScreen() -> NSScreen? {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return nil }
        let mouse = NSEvent.mouseLocation
        if let hit = screens.first(where: { $0.frame.insetBy(dx: -1, dy: -1).contains(mouse) }) {
            return hit
        }
        return NSScreen.main ?? screens.first
    }

    static func screenContaining(quartzRect rect: CGRect) -> NSScreen? {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return nil }
        let center = CGPoint(x: rect.midX, y: rect.midY)
        if let hit = screens.first(where: { quartzFrame(for: $0).insetBy(dx: -2, dy: -2).contains(center) }) {
            return hit
        }
        // 取交集面积最大的屏幕
        var bestScreen: NSScreen?
        var bestArea: CGFloat = 0
        for s in screens {
            let area = quartzFrame(for: s).intersection(rect)
            if !area.isNull {
                let px = area.width * area.height
                if px > bestArea {
                    bestArea = px
                    bestScreen = s
                }
            }
        }
        return bestScreen ?? activeScreen()
    }

    static func quartzFrame(for screen: NSScreen) -> CGRect {
        let pH = primaryScreenHeight()
        let f = screen.frame
        return CGRect(
            x: f.origin.x,
            y: pH - (f.origin.y + f.size.height),
            width: f.size.width,
            height: f.size.height
        )
    }

    static func quartzVisibleFrame(for screen: NSScreen) -> CGRect {
        let pH = primaryScreenHeight()
        let vf = screen.visibleFrame
        return CGRect(
            x: vf.origin.x,
            y: pH - (vf.origin.y + vf.size.height),
            width: vf.size.width,
            height: vf.size.height
        )
    }

    static func targetFinderRect(on screen: NSScreen, config: Config, cascadeIndex: Int = 0) -> CGRect {
        let qv = quartzVisibleFrame(for: screen)
        let maxW = max(480, Int(floor(qv.width)))
        let maxH = max(360, Int(floor(qv.height)))
        let w = min(maxW, max(config.minWidth, Int((qv.width * config.finderWidthRatio).rounded())))
        let h = min(maxH, max(config.minHeight, Int((qv.height * config.finderHeightRatio).rounded())))

        let baseX = Int(qv.origin.x.rounded()) + (Int(qv.width.rounded()) - w) / 2
        let baseY = Int(qv.origin.y.rounded()) + (Int(qv.height.rounded()) - h) / 2

        let step = config.cascadeOffset
        let offset = step > 0 ? ((cascadeIndex % 5) * step) : 0
        let x = min(max(Int(qv.origin.x.rounded()), baseX + offset), Int(qv.maxX.rounded()) - w)
        let y = min(max(Int(qv.origin.y.rounded()), baseY + offset), Int(qv.maxY.rounded()) - h)
        return CGRect(x: x, y: y, width: w, height: h)
    }

    static func targetPanelRect(on screen: NSScreen, config: Config) -> CGRect {
        let qv = quartzVisibleFrame(for: screen)
        let maxW = max(480, Int(floor(qv.width)))
        let maxH = max(360, Int(floor(qv.height)))
        let w = min(maxW, max(config.minWidth, Int((qv.width * config.panelWidthRatio).rounded())))
        let h = min(maxH, max(config.minHeight, Int((qv.height * config.panelHeightRatio).rounded())))
        let x = Int(qv.origin.x.rounded()) + (Int(qv.width.rounded()) - w) / 2
        let y = Int(qv.origin.y.rounded()) + (Int(qv.height.rounded()) - h) / 2
        return CGRect(x: x, y: y, width: w, height: h)
    }

    static func isNearlyFullscreen(bounds: CGRect, on screen: NSScreen) -> Bool {
        let qf = quartzFrame(for: screen)
        return abs(bounds.width - qf.width) <= 6 && abs(bounds.height - qf.height) <= 6
    }

    static func rectMatches(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = 3.0) -> Bool {
        abs(a.origin.x - b.origin.x) <= tolerance &&
        abs(a.origin.y - b.origin.y) <= tolerance &&
        abs(a.width - b.width) <= tolerance &&
        abs(a.height - b.height) <= tolerance
    }
}

// MARK: - 权限与 AX 辅助工具

enum Permissions {
    static let finderBundleID = "com.apple.finder"

    static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        if prompt {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            return AXIsProcessTrustedWithOptions(opts)
        }
        return AXIsProcessTrusted()
    }

    /// 检查向 Finder 发送 AppleEvents 的授权状态（askUser=true 时由系统弹窗询问）
    static func checkFinderAutomation(askUser: Bool) -> String {
        let targetDesc = NSAppleEventDescriptor(bundleIdentifier: finderBundleID)
        let status = AEDeterminePermissionToAutomateTarget(
            targetDesc.aeDesc,
            typeWildCard,
            typeWildCard,
            askUser
        )
        switch status {
        case noErr:
            return "authorized"
        case OSStatus(errAEEventWouldRequireUserConsent):
            return "requiresConsent"
        case OSStatus(errAEEventNotPermitted):
            return "denied"
        case OSStatus(procNotFound):
            return "finderNotRunning"
        default:
            return "error(\(status))"
        }
    }
}

enum AXHelper {
    static func stringAttr(_ el: AXUIElement, _ attr: String) -> String? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(el, attr as CFString, &value)
        guard err == .success, let str = value as? String else { return nil }
        return str
    }

    static func children(_ el: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &value)
        guard err == .success, let arr = value as? [AXUIElement] else { return [] }
        return arr
    }

    static func windows(_ appEl: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &value)
        guard err == .success, let arr = value as? [AXUIElement] else { return [] }
        return arr
    }

    static func getPosition(_ el: AXUIElement) -> CGPoint? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &value) == .success,
              let axVal = value,
              CFGetTypeID(axVal) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero
        AXValueGetValue(axVal as! AXValue, .cgPoint, &pt)
        return pt
    }

    static func getSize(_ el: AXUIElement) -> CGSize? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &value) == .success,
              let axVal = value,
              CFGetTypeID(axVal) == AXValueGetTypeID() else { return nil }
        var sz = CGSize.zero
        AXValueGetValue(axVal as! AXValue, .cgSize, &sz)
        return sz
    }

    static func getRect(_ el: AXUIElement) -> CGRect? {
        guard let pos = getPosition(el), let sz = getSize(el) else { return nil }
        return CGRect(origin: pos, size: sz)
    }

    @discardableResult
    static func setSize(_ el: AXUIElement, _ size: CGSize) -> Bool {
        var sz = size
        guard let val = AXValueCreate(.cgSize, &sz) else { return false }
        return AXUIElementSetAttributeValue(el, kAXSizeAttribute as CFString, val) == .success
    }

    @discardableResult
    static func setPosition(_ el: AXUIElement, _ point: CGPoint) -> Bool {
        var pt = point
        guard let val = AXValueCreate(.cgPoint, &pt) else { return false }
        return AXUIElementSetAttributeValue(el, kAXPositionAttribute as CFString, val) == .success
    }

    /// Size -> Position -> Size 三步法，避免跨屏幕或受限约束导致偏移
    @discardableResult
    static func setFrame(_ el: AXUIElement, rect: CGRect) -> Bool {
        let ok1 = setSize(el, rect.size)
        let ok2 = setPosition(el, rect.origin)
        let ok3 = setSize(el, rect.size)
        return ok1 || ok2 || ok3
    }

    static func isElementAlive(_ el: AXUIElement) -> Bool {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &value)
        return err == .success
    }
}

// MARK: - 窗口快照与 Finder 控制器

struct CGWindowSnapshot {
    var windowID: CGWindowID
    var ownerPID: pid_t
    var bounds: CGRect
    var isOnScreen: Bool
    var layer: Int
}

enum WindowScanner {
    static func finderPID() -> pid_t? {
        NSRunningApplication.runningApplications(withBundleIdentifier: Permissions.finderBundleID).first?.processIdentifier
    }

    static func finderWindows() -> [CGWindowSnapshot] {
        guard let fPid = finderPID() else { return [] }
        let rawList = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var result: [CGWindowSnapshot] = []
        result.reserveCapacity(16)
        for item in rawList {
            guard let pid = item[kCGWindowOwnerPID as String] as? pid_t, pid == fPid else { continue }
            let layer = item[kCGWindowLayer as String] as? Int ?? -1
            guard layer == 0 else { continue }
            guard let wid = item[kCGWindowNumber as String] as? CGWindowID else { continue }
            guard let dict = item[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dict) else { continue }
            let onScreen = (item[kCGWindowIsOnscreen as String] as? Bool)
                ?? ((item[kCGWindowIsOnscreen as String] as? Int ?? 0) != 0)
            result.append(CGWindowSnapshot(
                windowID: wid,
                ownerPID: pid,
                bounds: bounds,
                isOnScreen: onScreen,
                layer: layer
            ))
        }
        return result
    }
}

enum FinderInspectionResult {
    case notFinderWindow
    case info(name: String, toolbarVisible: Bool, bounds: CGRect)
    case permissionDenied(Int)
    case error(Int, String)
}

final class FinderController {
    private func runAppleScript(_ source: String) -> (descriptor: NSAppleEventDescriptor?, errorCode: Int?, errorMessage: String?) {
        guard let script = NSAppleScript(source: source) else {
            return (nil, -1, "AppleScript 初始化失败")
        }
        var errInfo: NSDictionary?
        let desc = script.executeAndReturnError(&errInfo)
        if let errInfo {
            let code = errInfo[NSAppleScript.errorNumber] as? Int ?? -1
            let msg = errInfo[NSAppleScript.errorMessage] as? String ?? "未知 AppleScript 错误"
            return (nil, code, msg)
        }
        return (desc, nil, nil)
    }

    func inspectWindow(windowID: CGWindowID) -> FinderInspectionResult {
        let src = """
        tell application "Finder"
            if not (exists Finder window id \(windowID)) then return "NOT_FINDER"
            set w to Finder window id \(windowID)
            set tb to toolbar visible of w
            set nm to name of w
            set b to bounds of w
            return (tb as text) & tab & (item 1 of b) & "," & (item 2 of b) & "," & (item 3 of b) & "," & (item 4 of b) & tab & nm
        end tell
        """
        let res = runAppleScript(src)
        if let code = res.errorCode {
            if code == -1743 {
                return .permissionDenied(code)
            }
            return .error(code, res.errorMessage ?? "")
        }
        guard let text = res.descriptor?.stringValue else {
            return .notFinderWindow
        }
        if text == "NOT_FINDER" {
            return .notFinderWindow
        }
        let parts = text.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return .notFinderWindow }
        let toolbarVisible = (String(parts[0]).lowercased() == "true")
        let coords = parts[1].split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard coords.count == 4 else { return .notFinderWindow }
        let l = coords[0], t = coords[1], r = coords[2], b = coords[3]
        let rect = CGRect(x: l, y: t, width: max(0, r - l), height: max(0, b - t))
        let name = parts.count >= 3 ? String(parts[2]) : ""
        return .info(name: name, toolbarVisible: toolbarVisible, bounds: rect)
    }

    @discardableResult
    func setWindowBounds(windowID: CGWindowID, currentBounds: CGRect?, targetRect: CGRect) -> Bool {
        // 如果有辅助功能权限，先用 AXUIElement 快速定位减少视觉闪烁
        if Permissions.isAccessibilityTrusted(),
           let fPid = WindowScanner.finderPID(),
           let oldBounds = currentBounds {
            let appEl = AXUIElementCreateApplication(fPid)
            for axWin in AXHelper.windows(appEl) {
                if let axRect = AXHelper.getRect(axWin),
                   ScreenGeometry.rectMatches(axRect, oldBounds, tolerance: 6.0) {
                    _ = AXHelper.setFrame(axWin, rect: targetRect)
                    break
                }
            }
        }

        // 用 Finder window id <wid> 精确设置边界（防止多窗口错乱并绕开无 AX 权限限制）
        let l = Int(targetRect.origin.x.rounded())
        let t = Int(targetRect.origin.y.rounded())
        let r = l + Int(targetRect.size.width.rounded())
        let b = t + Int(targetRect.size.height.rounded())
        let src = """
        tell application "Finder"
            if exists Finder window id \(windowID) then
                set bounds of Finder window id \(windowID) to {\(l), \(t), \(r), \(b)}
                return "OK"
            end if
            return "MISSING"
        end tell
        """
        let res = runAppleScript(src)
        return res.errorCode == nil && res.descriptor?.stringValue == "OK"
    }

    func listAllFinderWindows() -> [FinderWindowDTO] {
        let src = """
        tell application "Finder"
            set out to ""
            set winCount to count of Finder windows
            repeat with i from 1 to winCount
                set w to Finder window i
                set wid to id of w
                set nm to name of w
                set tb to toolbar visible of w
                set b to bounds of w
                set out to out & wid & tab & (tb as text) & tab & (item 1 of b) & "," & (item 2 of b) & "," & (item 3 of b) & "," & (item 4 of b) & tab & nm & linefeed
            end repeat
            return out
        end tell
        """
        let res = runAppleScript(src)
        guard res.errorCode == nil, let raw = res.descriptor?.stringValue else { return [] }
        var list: [FinderWindowDTO] = []
        for line in raw.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false)
            guard parts.count >= 3,
                  let wid = Int(parts[0]) else { continue }
            let tb = String(parts[1]).lowercased() == "true"
            let coords = parts[2].split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            let name = parts.count >= 4 ? String(parts[3]) : ""
            list.append(FinderWindowDTO(windowID: wid, name: name, toolbarVisible: tb, bounds: coords))
        }
        return list
    }

    @discardableResult
    func normalizeAllOpenWindows(
        config: Config,
        openNewIfEmpty: Bool = false,
        activateFinder: Bool = false
    ) -> [CGWindowID: CGRect] {
        var windows = listAllFinderWindows()
        if windows.isEmpty && openNewIfEmpty {
            _ = runAppleScript("tell application \"Finder\" to make new Finder window")
            usleep(60_000)
            windows = listAllFinderWindows()
        }
        var adjusted: [CGWindowID: CGRect] = [:]
        for (idx, w) in windows.enumerated() {
            if config.skipToolbarlessWindows && !w.toolbarVisible {
                continue
            }
            guard w.bounds.count == 4 else { continue }
            let rect = CGRect(
                x: w.bounds[0],
                y: w.bounds[1],
                width: max(0, w.bounds[2] - w.bounds[0]),
                height: max(0, w.bounds[3] - w.bounds[1])
            )
            guard let screen = ScreenGeometry.screenContaining(quartzRect: rect) ?? ScreenGeometry.activeScreen() else {
                continue
            }
            if ScreenGeometry.isNearlyFullscreen(bounds: rect, on: screen) {
                continue
            }
            let target = ScreenGeometry.targetFinderRect(on: screen, config: config, cascadeIndex: idx)
            if setWindowBounds(windowID: CGWindowID(w.windowID), currentBounds: rect, targetRect: target) {
                adjusted[CGWindowID(w.windowID)] = target
            }
        }
        if activateFinder {
            _ = runAppleScript("tell application \"Finder\" to activate")
        }
        return adjusted
    }
}

// MARK: - 下载/另存为/打开面板默认尺寸同步器（静态零权限层）

enum SavePanelManager {
    private static let expandedStateKeys = [
        "NSNavPanelExpandedStateForSaveMode",
        "NSNavPanelExpandedStateForSaveMode2"
    ]
    private static let sizeKeys = [
        "NSNavPanelExpandedSizeForSaveMode",
        "NSNavPanelExpandedSizeForOpenMode",
        "NSNavPanelExpandedSizeForSaveMode2",
        "NSNavPanelExpandedSizeForOpenMode2"
    ]
    private static let skipDomainPrefixes = [
        "com.apple.security",
        "com.apple.loginwindow",
        "com.apple.dock",
        "com.apple.systemuiserver",
        ".GlobalPreferences",
        "PBS"
    ]

    private static let allowedAppleDomains: Set<String> = [
        "com.apple.finder",
        "com.apple.ScriptEditor2",
        "com.apple.systempreferences"
    ]

    static func formattedPanelSizeString(on screen: NSScreen, config: Config) -> String {
        let r = ScreenGeometry.targetPanelRect(on: screen, config: config)
        return "{\(Int(r.width.rounded())), \(Int(r.height.rounded()))}"
    }

    private static func syncGlobalDomain(sizeStr: String) {
        for k in expandedStateKeys {
            CFPreferencesSetValue(
                k as CFString,
                nil,
                kCFPreferencesAnyApplication,
                kCFPreferencesCurrentUser,
                kCFPreferencesCurrentHost
            )
            CFPreferencesSetValue(
                k as CFString,
                kCFBooleanTrue,
                kCFPreferencesAnyApplication,
                kCFPreferencesCurrentUser,
                kCFPreferencesAnyHost
            )
        }
        for k in sizeKeys {
            CFPreferencesSetValue(
                k as CFString,
                nil,
                kCFPreferencesAnyApplication,
                kCFPreferencesCurrentUser,
                kCFPreferencesCurrentHost
            )
            CFPreferencesSetValue(
                k as CFString,
                sizeStr as CFString,
                kCFPreferencesAnyApplication,
                kCFPreferencesCurrentUser,
                kCFPreferencesAnyHost
            )
        }
        CFPreferencesSynchronize(kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
        CFPreferencesSynchronize(kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }

    private static func syncSingleDomain(_ domain: String, sizeStr: String) -> Bool {
        guard !domain.isEmpty, !domain.hasPrefix(".") else { return false }
        if domain.hasPrefix("com.apple.") && !allowedAppleDomains.contains(domain) { return false }
        if skipDomainPrefixes.contains(where: { domain.hasPrefix($0) }) { return false }

        let existingSave = CFPreferencesCopyAppValue("NSNavPanelExpandedSizeForSaveMode" as CFString, domain as CFString)
        let existingOpen = CFPreferencesCopyAppValue("NSNavPanelExpandedSizeForOpenMode" as CFString, domain as CFString)
        let existingSave2 = CFPreferencesCopyAppValue("NSNavPanelExpandedSizeForSaveMode2" as CFString, domain as CFString)
        let existingOpen2 = CFPreferencesCopyAppValue("NSNavPanelExpandedSizeForOpenMode2" as CFString, domain as CFString)
        guard existingSave != nil || existingOpen != nil || existingSave2 != nil || existingOpen2 != nil else {
            return false
        }

        var needsSync = false
        for k in expandedStateKeys {
            if let current = CFPreferencesCopyAppValue(k as CFString, domain as CFString) as? Bool, current == true {
                continue
            }
            CFPreferencesSetAppValue(k as CFString, kCFBooleanTrue, domain as CFString)
            needsSync = true
        }
        let existingMap: [String: Any?] = [
            "NSNavPanelExpandedSizeForSaveMode": existingSave,
            "NSNavPanelExpandedSizeForOpenMode": existingOpen,
            "NSNavPanelExpandedSizeForSaveMode2": existingSave2,
            "NSNavPanelExpandedSizeForOpenMode2": existingOpen2
        ]
        for k in sizeKeys {
            let val = existingMap[k] ?? nil
            if val != nil || k == "NSNavPanelExpandedSizeForSaveMode" || k == "NSNavPanelExpandedSizeForOpenMode" {
                if let existingStr = val as? String, existingStr == sizeStr {
                    continue
                }
                CFPreferencesSetAppValue(k as CFString, sizeStr as CFString, domain as CFString)
                needsSync = true
            }
        }
        if needsSync {
            CFPreferencesAppSynchronize(domain as CFString)
            return true
        }
        return false
    }

    static func syncSingleAppIfNeeded(bundleID: String, sizeStr: String) -> Bool {
        syncGlobalDomain(sizeStr: sizeStr)
        return syncSingleDomain(bundleID, sizeStr: sizeStr)
    }

    static func syncDefaults(config: Config, overrideSizeStr: String? = nil) -> (panelSizeString: String, updatedDomains: Int) {
        let sizeStr: String
        if let overrideSizeStr {
            sizeStr = overrideSizeStr
        } else {
            let targetScreen = ScreenGeometry.activeScreen() ?? NSScreen.main ?? NSScreen.screens.first
            guard let screen = targetScreen else { return ("{1280, 720}", 0) }
            sizeStr = formattedPanelSizeString(on: screen, config: config)
        }

        // 1. 写入 NSGlobalDomain（kCFPreferencesAnyApplication + kCFPreferencesAnyHost，对应 defaults write -g）
        syncGlobalDomain(sizeStr: sizeStr)

        // 2. 仅通过 cfprefsd 同步 ~/Library/Preferences 第一层第三方应用与白名单域（绝不直接 open 受 TCC 保护的 com.apple.* 或 Containers 文件）
        var updatedCount = 0
        let fm = FileManager.default
        if let names = try? fm.contentsOfDirectory(atPath: AppPaths.preferencesDir.path) {
            for filename in names where filename.hasSuffix(".plist") {
                let domain = String(filename.dropLast(".plist".count))
                if syncSingleDomain(domain, sizeStr: sizeStr) {
                    updatedCount += 1
                }
            }
        }

        // 3. 同步 Finder 自带的 Save/Open 面板默认值
        CFPreferencesSetAppValue("NSNavPanelExpandedStateForSaveMode" as CFString, kCFBooleanTrue, Permissions.finderBundleID as CFString)
        CFPreferencesSetAppValue("NSNavPanelExpandedSizeForSaveMode" as CFString, sizeStr as CFString, Permissions.finderBundleID as CFString)
        CFPreferencesSetAppValue("NSNavPanelExpandedSizeForOpenMode" as CFString, sizeStr as CFString, Permissions.finderBundleID as CFString)
        CFPreferencesAppSynchronize(Permissions.finderBundleID as CFString)

        return (sizeStr, updatedCount)
    }

    static func readGlobalPanelSizes() -> (save: String?, open: String?) {
        let save = CFPreferencesCopyValue(
            "NSNavPanelExpandedSizeForSaveMode" as CFString,
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        ) as? String
        let open = CFPreferencesCopyValue(
            "NSNavPanelExpandedSizeForOpenMode" as CFString,
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        ) as? String
        return (save, open)
    }
}

// MARK: - AXObserver 实时弹窗拦截器（辅助功能增强层）

private func axObserverCallback(
    observer: AXObserver,
    element: AXUIElement,
    notification: CFString,
    refcon: UnsafeMutableRawPointer?
) {
    guard let refcon else { return }
    let interceptor = Unmanaged<SavePanelInterceptor>.fromOpaque(refcon).takeUnretainedValue()
    interceptor.handleNotification(element: element, notification: notification as String)
}

final class SavePanelInterceptor {
    private var observer: AXObserver?
    private var observedPID: pid_t = 0
    private var handledPanels: [(pid: pid_t, element: AXUIElement)] = []
    private var configProvider: () -> Config

    init(configProvider: @escaping () -> Config) {
        self.configProvider = configProvider
    }

    func attachToFrontmostAppIfTrusted() {
        let cfg = configProvider()
        guard cfg.manageSaveOpenPanels, Permissions.isAccessibilityTrusted() else {
            detach()
            return
        }
        guard let front = NSWorkspace.shared.frontmostApplication else { return }
        let pid = front.processIdentifier
        if pid == getpid() { return }
        if pid == observedPID && observer != nil { return }

        detach()

        var newObserver: AXObserver?
        let err = AXObserverCreate(pid, axObserverCallback, &newObserver)
        guard err == .success, let obs = newObserver else { return }

        let appEl = AXUIElementCreateApplication(pid)
        let refcon = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        AXObserverAddNotification(obs, appEl, kAXWindowCreatedNotification as CFString, refcon)
        AXObserverAddNotification(obs, appEl, kAXSheetCreatedNotification as CFString, refcon)
        AXObserverAddNotification(obs, appEl, kAXFocusedWindowChangedNotification as CFString, refcon)

        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        self.observer = obs
        self.observedPID = pid
    }

    func detach() {
        if let obs = observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        }
        observer = nil
        observedPID = 0
    }

    func pruneDeadPanels() {
        handledPanels.removeAll { !AXHelper.isElementAlive($0.element) }
    }

    func handleNotification(element: AXUIElement, notification: String) {
        let cfg = configProvider()
        guard cfg.manageSaveOpenPanels, Permissions.isAccessibilityTrusted() else { return }

        // 延迟 30ms 与 100ms 复核：避免宿主 App 在弹出瞬间回写上一次缓存窗口尺寸
        inspectAndAdjustIfPanel(element, forceRecheck: false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            self?.inspectAndAdjustIfPanel(element, forceRecheck: true)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.11) { [weak self] in
            self?.inspectAndAdjustIfPanel(element, forceRecheck: true)
        }
    }

    private func findPanelElement(startingFrom root: AXUIElement) -> AXUIElement? {
        if let ident = AXHelper.stringAttr(root, kAXIdentifierAttribute),
           ident == "save-panel" || ident == "open-panel" {
            return root
        }
        // 检查一层子窗口/Sheet
        for child in AXHelper.children(root) {
            if let ident = AXHelper.stringAttr(child, kAXIdentifierAttribute),
               ident == "save-panel" || ident == "open-panel" {
                return child
            }
        }
        return nil
    }

    private func isAlreadyHandled(_ panel: AXUIElement, pid: pid_t) -> Bool {
        handledPanels.contains { $0.pid == pid && CFEqual($0.element, panel) }
    }

    private func inspectAndAdjustIfPanel(_ element: AXUIElement, forceRecheck: Bool) {
        guard let panel = findPanelElement(startingFrom: element) else { return }
        var pid: pid_t = 0
        AXUIElementGetPid(panel, &pid)

        if !forceRecheck && isAlreadyHandled(panel, pid: pid) {
            return
        }
        // 如果是首次进入，先清理失效面板并登记
        let firstTime = !isAlreadyHandled(panel, pid: pid)
        if firstTime {
            pruneDeadPanels()
            handledPanels.append((pid: pid, element: panel))
        } else {
            // 若在二次复核时面板刚好被用户快速关闭则退出
            if !AXHelper.isElementAlive(panel) { return }
        }

        let cfg = configProvider()
        guard let screen = ScreenGeometry.activeScreen() ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let targetRect = ScreenGeometry.targetPanelRect(on: screen, config: cfg)
        let role = AXHelper.stringAttr(panel, kAXRoleAttribute) ?? ""
        let subrole = AXHelper.stringAttr(panel, kAXSubroleAttribute) ?? ""

        if role == (kAXSheetRole as String) || subrole == "AXSheet" {
            // Sheet 内嵌下拉面板仅设置尺寸，由系统保持相对父窗口顶部居中
            _ = AXHelper.setSize(panel, targetRect.size)
            if firstTime {
                Logger.shared.log("已固定面板 Sheet 尺寸: pid=\(pid) size=\(Int(targetRect.width))x\(Int(targetRect.height))")
            }
        } else {
            // 独立下载保存 / 打开模态窗口：设置尺寸并居中到当前活跃屏幕
            _ = AXHelper.setFrame(panel, rect: targetRect)
            if firstTime {
                Logger.shared.log("已固定并居中面板弹窗: pid=\(pid) rect=(\(Int(targetRect.origin.x)), \(Int(targetRect.origin.y)), \(Int(targetRect.width)), \(Int(targetRect.height)))")
            }
        }
    }
}

// MARK: - Finder AXObserver 监听器（纯事件驱动零轮询引擎）

private func finderAXCallback(
    observer: AXObserver,
    element: AXUIElement,
    notification: CFString,
    refcon: UnsafeMutableRawPointer?
) {
    guard let refcon else { return }
    let watcher = Unmanaged<FinderAXWatcher>.fromOpaque(refcon).takeUnretainedValue()
    watcher.handleNotification()
}

final class FinderAXWatcher {
    private var observer: AXObserver?
    private var observedPID: pid_t = 0
    private let onEvent: () -> Void

    init(onEvent: @escaping () -> Void) {
        self.onEvent = onEvent
    }

    func attachIfTrusted() {
        guard Permissions.isAccessibilityTrusted(),
              let pid = WindowScanner.finderPID() else {
            detach()
            return
        }
        if pid == observedPID && observer != nil { return }

        detach()

        var newObserver: AXObserver?
        guard AXObserverCreate(pid, finderAXCallback, &newObserver) == .success,
              let obs = newObserver else { return }

        let appEl = AXUIElementCreateApplication(pid)
        let refcon = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        AXObserverAddNotification(obs, appEl, kAXWindowCreatedNotification as CFString, refcon)
        AXObserverAddNotification(obs, appEl, kAXMainWindowChangedNotification as CFString, refcon)
        AXObserverAddNotification(obs, appEl, kAXFocusedWindowChangedNotification as CFString, refcon)

        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        self.observer = obs
        self.observedPID = pid
    }

    func detach() {
        if let obs = observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        }
        observer = nil
        observedPID = 0
    }

    func handleNotification() {
        DispatchQueue.main.async { [weak self] in
            self?.onEvent()
        }
    }
}

// MARK: - 守护主控循环

final class WindowGuardDaemon: NSObject {
    private let configStore = ConfigStore()
    private let finderController = FinderController()
    private lazy var panelInterceptor = SavePanelInterceptor { [weak self] in
        self?.configStore.current().config ?? .defaultConfig
    }
    private lazy var finderAXWatcher = FinderAXWatcher { [weak self] in
        self?.onFinderAXEvent()
    }

    private var handledFinderWindowIDs: Set<CGWindowID> = []
    private var ignoredWindowIDs: Set<CGWindowID> = []
    private var lastOnScreenWindows: [CGWindowID: CGRect] = [:]
    private var lastWindowStates: [CGWindowID: Bool] = [:] // wid -> isOnScreen
    private var retryAfterError: [CGWindowID: Date] = [:]

    private let syncQueue = DispatchQueue(label: "com.local.FinderWindowGuard.sync", qos: .utility)
    private var timer: Timer?
    private var syncTimer: Timer?
    private var axCheckTimer: Timer?
    private var axCheckRemaining: Int = 0
    private var axTrusted: Bool = false
    private var currentInterval: TimeInterval = 0.45
    private var finderAutomationStatus: String = "unknown"
    private var lastAutomationWarnDate: Date?
    private var lastActionDesc: String = "initialized"
    private var lastPanelSyncDesc: String = ""
    private var statePersistTick: Int = 0

    func start() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        configStore.ensureDefaultFileExists()
        let cfg = configStore.current().config

        Logger.shared.log("FinderWindowGuard daemon 启动中 (pid=\(getpid()))")

        // 非阻塞异步检测对 Finder 的 AppleEvents 权限，避免启动卡死
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let status = Permissions.checkFinderAutomation(askUser: true)
            DispatchQueue.main.async {
                self?.finderAutomationStatus = status
                Logger.shared.log("Finder 自动化权限状态: \(status)")
                self?.persistState()
            }
        }

        // 启动时先记录当前已有 Finder 窗口为存量基线（只处理后续新打开或通过 --normalize-now 归位）
        seedInitialFinderWindows()

        if cfg.syncNavPanelDefaults {
            syncPanelsIfNeeded(reason: "启动初始同步", forceLog: true)
        }

        registerWorkspaceObservers()
        refreshMonitoringMode()

        // 每 30 分钟巡检一次面板默认尺寸
        syncTimer = Timer.scheduledTimer(withTimeInterval: 1800, repeats: true) { [weak self] _ in
            self?.syncPanelsIfNeeded(reason: "定时巡检")
        }

        persistState()
        app.run()
    }

    private func isFinderFrontmost() -> Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Permissions.finderBundleID
    }

    private func refreshMonitoringMode() {
        let nowTrusted = Permissions.isAccessibilityTrusted()
        if !axTrusted && nowTrusted {
            Logger.shared.log("已检测到辅助功能权限开启，切换为纯事件驱动零轮询模式")
            axCheckTimer?.invalidate()
            axCheckTimer = nil
        }
        axTrusted = nowTrusted

        if axTrusted {
            timer?.invalidate()
            timer = nil
            finderAXWatcher.attachIfTrusted()
            panelInterceptor.attachToFrontmostAppIfTrusted()
        } else {
            finderAXWatcher.detach()
            panelInterceptor.detach()
            if isFinderFrontmost() {
                rescheduleTimer(interval: 0.45)
            } else {
                timer?.invalidate()
                timer = nil
            }
        }
    }

    private func startAXPollCheckTimer() {
        axCheckTimer?.invalidate()
        axCheckRemaining = 60 // 最多检测 120 秒（每 2 秒一次）
        axCheckTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] t in
            guard let self else {
                t.invalidate()
                return
            }
            if Permissions.isAccessibilityTrusted() {
                self.refreshMonitoringMode()
                self.persistState()
                t.invalidate()
                self.axCheckTimer = nil
                return
            }
            self.axCheckRemaining -= 1
            if self.axCheckRemaining <= 0 {
                t.invalidate()
                self.axCheckTimer = nil
            }
        }
    }

    private func onFinderAXEvent() {
        scanFinderWindows()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.scanFinderWindows()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { [weak self] in
            self?.scanFinderWindows()
        }
    }

    private func seedInitialFinderWindows() {
        let snapshots = WindowScanner.finderWindows()
        for w in snapshots {
            lastWindowStates[w.windowID] = w.isOnScreen
            if w.isOnScreen && w.bounds.width >= 120 && w.bounds.height >= 120 {
                handledFinderWindowIDs.insert(w.windowID)
                lastOnScreenWindows[w.windowID] = w.bounds
            }
        }
        Logger.shared.log("已登记存量 Finder 窗口数: \(handledFinderWindowIDs.count)")
    }

    private func registerWorkspaceObservers() {
        let wsNC = NSWorkspace.shared.notificationCenter
        wsNC.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let self else { return }
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let isFinder = app?.bundleIdentifier == Permissions.finderBundleID
            self.refreshMonitoringMode()
            if isFinder {
                self.scanFinderWindows()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
                    self?.scanFinderWindows()
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
                    self?.scanFinderWindows()
                }
            }
        }

        wsNC.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let self else { return }
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            if app?.bundleIdentifier == Permissions.finderBundleID {
                self.refreshMonitoringMode()
                self.onFinderAXEvent()
            }
        }

        wsNC.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.scanFinderWindows()
        }

        wsNC.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let self else { return }
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard let bundleID = app?.bundleIdentifier,
                  !bundleID.isEmpty,
                  (!bundleID.hasPrefix("com.apple.") || bundleID == Permissions.finderBundleID) else {
                return
            }
            self.syncSingleAppPanelIfNeeded(bundleID: bundleID)
        }

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Logger.shared.log("检测到屏幕参数变化，刷新面板默认尺寸")
            self?.syncPanelsIfNeeded(reason: "屏幕变化")
        }

        let distNC = DistributedNotificationCenter.default()
        distNC.addObserver(
            forName: GuardNotifications.normalizeNow,
            object: nil,
            queue: .main,
            using: { [weak self] _ in
                guard let self else { return }
                let cfg = self.configStore.current().config
                let adjusted = self.finderController.normalizeAllOpenWindows(
                    config: cfg,
                    openNewIfEmpty: true,
                    activateFinder: true
                )
                for (wid, rect) in adjusted {
                    self.handledFinderWindowIDs.insert(wid)
                    self.lastOnScreenWindows[wid] = rect
                    self.lastWindowStates[wid] = true
                }
                self.lastActionDesc = "manual-normalize count=\(adjusted.count)"
                Logger.shared.log("收到重置访达窗口指令：已归位居中窗口 \(adjusted.count) 个")
                if cfg.syncNavPanelDefaults {
                    self.syncPanelsIfNeeded(reason: "手动重置访达窗口")
                }
                self.persistState()
            }
        )

        distNC.addObserver(
            forName: GuardNotifications.promptAX,
            object: nil,
            queue: .main,
            using: { [weak self] _ in
                guard let self else { return }
                let trusted = Permissions.isAccessibilityTrusted(prompt: true)
                Logger.shared.log("已触发辅助功能权限请求弹窗 (当前 trusted=\(trusted))")
                self.refreshMonitoringMode()
                if !trusted {
                    self.startAXPollCheckTimer()
                }
                self.persistState()
            }
        )
    }

    private func rescheduleTimer(interval: TimeInterval) {
        if let timer, abs(currentInterval - interval) < 0.01, timer.isValid {
            return
        }
        timer?.invalidate()
        currentInterval = interval
        let t = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.tick()
        }
        t.tolerance = interval * 0.20
        timer = t
    }

    private func syncSingleAppPanelIfNeeded(bundleID: String) {
        let cfg = configStore.current().config
        guard cfg.syncNavPanelDefaults else { return }
        let targetScreen = ScreenGeometry.activeScreen() ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen = targetScreen else { return }
        let sizeStr = SavePanelManager.formattedPanelSizeString(on: screen, config: cfg)
        syncQueue.async { [weak self] in
            let updated = SavePanelManager.syncSingleAppIfNeeded(bundleID: bundleID, sizeStr: sizeStr)
            if updated {
                DispatchQueue.main.async {
                    self?.lastPanelSyncDesc = sizeStr
                    Logger.shared.log("[应用退出校准] 同步面板默认尺寸 \(bundleID) -> \(sizeStr)")
                    self?.persistState()
                }
            }
        }
    }

    private func syncPanelsIfNeeded(reason: String, forceLog: Bool = false) {
        let cfg = configStore.current().config
        guard cfg.syncNavPanelDefaults else { return }
        let targetScreen = ScreenGeometry.activeScreen() ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen = targetScreen else { return }
        let sizeStr = SavePanelManager.formattedPanelSizeString(on: screen, config: cfg)
        syncQueue.async { [weak self] in
            let res = SavePanelManager.syncDefaults(config: cfg, overrideSizeStr: sizeStr)
            DispatchQueue.main.async {
                guard let self else { return }
                self.lastPanelSyncDesc = res.panelSizeString
                if forceLog || res.updatedDomains > 0 {
                    Logger.shared.log("[\(reason)] 同步面板默认尺寸 \(res.panelSizeString) (更新域数=\(res.updatedDomains))")
                }
                self.persistState()
            }
        }
    }

    private func tick() {
        scanFinderWindows()

        statePersistTick += 1
        if statePersistTick >= 20 {
            statePersistTick = 0
            persistState()
        }
    }

    private func scanFinderWindows() {
        let cfg = configStore.current().config
        let snapshots = WindowScanner.finderWindows()
        let aliveIDs = Set(snapshots.map(\.windowID))

        // 1. 仅在窗口彻底消失（从所有图层退出，代表真正关闭）时才移除已处理标记
        handledFinderWindowIDs = handledFinderWindowIDs.intersection(aliveIDs)
        ignoredWindowIDs = ignoredWindowIDs.intersection(aliveIDs)
        lastWindowStates = lastWindowStates.filter { aliveIDs.contains($0.key) }
        retryAfterError = retryAfterError.filter { aliveIDs.contains($0.key) }

        // 2. 找出本轮刚从 onScreen=1 切换到 onScreen=0 且仍存活的已接管窗口（用于识别同窗 Tab 切换）
        var hiddenHandledBounds: [CGRect] = []
        for snap in snapshots {
            let wid = snap.windowID
            let prevOnScreen = lastWindowStates[wid] ?? false
            if prevOnScreen && !snap.isOnScreen && handledFinderWindowIDs.contains(wid),
               let prevRect = lastOnScreenWindows[wid] {
                hiddenHandledBounds.append(prevRect)
            }
        }

        // 3. 清理已不存在的旧 onScreen 缓存，并在本轮结束时更新状态
        defer {
            lastOnScreenWindows = lastOnScreenWindows.filter { aliveIDs.contains($0.key) }
            for snap in snapshots {
                lastWindowStates[snap.windowID] = snap.isOnScreen
                if snap.isOnScreen && snap.bounds.width >= 120 && snap.bounds.height >= 120 {
                    lastOnScreenWindows[snap.windowID] = snap.bounds
                }
            }
        }

        // 4. 筛选新出现且可视的候选窗口
        let now = Date()
        let candidates = snapshots.filter { snap in
            guard snap.isOnScreen else { return false }
            guard snap.bounds.width >= 120 && snap.bounds.height >= 120 else { return false }
            let wid = snap.windowID
            if handledFinderWindowIDs.contains(wid) || ignoredWindowIDs.contains(wid) { return false }
            if let retryDate = retryAfterError[wid], now < retryDate { return false }
            return true
        }

        guard !candidates.isEmpty else { return }

        for snap in candidates {
            let wid = snap.windowID

            // 检查是否属于同窗口标签页新建/切换（Cmd+T）
            if hiddenHandledBounds.contains(where: { ScreenGeometry.rectMatches($0, snap.bounds, tolerance: 6.0) }) {
                handledFinderWindowIDs.insert(wid)
                lastActionDesc = "tab-inherit wid=\(wid)"
                Logger.shared.log("检测到标签页切换/新建，沿用当前窗口尺寸位置 (wid=\(wid))")
                continue
            }

            switch finderController.inspectWindow(windowID: wid) {
            case .notFinderWindow:
                ignoredWindowIDs.insert(wid)

            case .permissionDenied(let code):
                finderAutomationStatus = "denied(\(code))"
                retryAfterError[wid] = Date().addingTimeInterval(10.0)
                if lastAutomationWarnDate == nil || Date().timeIntervalSince(lastAutomationWarnDate!) > 30 {
                    lastAutomationWarnDate = Date()
                    Logger.shared.log("无权控制 Finder (err=\(code))，请在「系统设置 -> 隐私与安全性 -> 自动化」允许 FinderWindowGuard 控制访达")
                }

            case .error(let code, let msg):
                retryAfterError[wid] = Date().addingTimeInterval(3.0)
                Logger.shared.log("检查 Finder 窗口失败 wid=\(wid) err=\(code) msg=\(msg)")

            case .info(let name, let toolbarVisible, let currentBounds):
                finderAutomationStatus = "authorized"
                if cfg.skipToolbarlessWindows && !toolbarVisible {
                    ignoredWindowIDs.insert(wid)
                    Logger.shared.log("跳过无工具栏窗口（如 DMG 安装页）: wid=\(wid) name=\(name)")
                    continue
                }

                guard let screen = ScreenGeometry.activeScreen()
                    ?? ScreenGeometry.screenContaining(quartzRect: currentBounds)
                    ?? NSScreen.screens.first else {
                    handledFinderWindowIDs.insert(wid)
                    continue
                }

                if ScreenGeometry.isNearlyFullscreen(bounds: currentBounds, on: screen) {
                    handledFinderWindowIDs.insert(wid)
                    Logger.shared.log("跳过原生全屏 Finder 窗口: wid=\(wid) name=\(name)")
                    continue
                }

                let cascadeIdx = handledFinderWindowIDs.count
                let target = ScreenGeometry.targetFinderRect(on: screen, config: cfg, cascadeIndex: cascadeIdx)

                if ScreenGeometry.rectMatches(currentBounds, target, tolerance: 2.0) {
                    handledFinderWindowIDs.insert(wid)
                    Logger.shared.log("新 Finder 窗口已符合标准尺寸: wid=\(wid) name=\(name)")
                } else {
                    let ok = finderController.setWindowBounds(windowID: wid, currentBounds: currentBounds, targetRect: target)
                    if ok {
                        handledFinderWindowIDs.insert(wid)
                        lastOnScreenWindows[wid] = target
                        lastActionDesc = "centered wid=\(wid) name=\(name) (\(Int(target.width))x\(Int(target.height)))"
                        Logger.shared.log("已固定并居中新 Finder 窗口: wid=\(wid) name=\"\(name)\" -> (\(Int(target.origin.x)), \(Int(target.origin.y)), \(Int(target.width))x\(Int(target.height))) on \(screen.localizedName)")
                    } else {
                        retryAfterError[wid] = Date().addingTimeInterval(1.0)
                        Logger.shared.log("设置 Finder 窗口边界未成功，稍后重试: wid=\(wid)")
                    }
                }
            }
        }

        persistState()
    }

    private func persistState() {
        let cfg = configStore.current().config
        let active = ScreenGeometry.activeScreen() ?? NSScreen.main ?? NSScreen.screens.first
        let targetRect = active.map { ScreenGeometry.targetFinderRect(on: $0, config: cfg) } ?? .zero
        let targetArr = [
            Int(targetRect.origin.x.rounded()),
            Int(targetRect.origin.y.rounded()),
            Int(targetRect.maxX.rounded()),
            Int(targetRect.maxY.rounded())
        ]
        let panelStr = active.map { SavePanelManager.formattedPanelSizeString(on: $0, config: cfg) } ?? lastPanelSyncDesc

        let state = DaemonState(
            pid: getpid(),
            updatedAt: Date(),
            accessibilityTrusted: Permissions.isAccessibilityTrusted(),
            finderAutomationStatus: finderAutomationStatus,
            activeScreenName: active?.localizedName ?? "unknown",
            targetFinderBounds: targetArr,
            targetPanelSize: panelStr,
            handledWindowCount: handledFinderWindowIDs.count,
            lastAction: lastActionDesc
        )

        if let data = try? JSONCodec.encoder().encode(state) {
            try? data.write(to: AppPaths.stateFile, options: .atomic)
        }
    }
}

// MARK: - CLI 入口

func buildStatusReport(configStore: ConfigStore, finder: FinderController) -> StatusReport {
    let cfg = configStore.current().config
    let screens = NSScreen.screens
    let mainName = (ScreenGeometry.activeScreen() ?? NSScreen.main ?? screens.first)?.localizedName ?? "none"
    let primary = screens.first

    let screenDTOs: [ScreenSummaryDTO] = screens.map { s in
        let f = ScreenGeometry.quartzFrame(for: s)
        let qv = ScreenGeometry.quartzVisibleFrame(for: s)
        let tf = ScreenGeometry.targetFinderRect(on: s, config: cfg)
        let tp = ScreenGeometry.targetPanelRect(on: s, config: cfg)
        return ScreenSummaryDTO(
            name: s.localizedName,
            isMain: s == primary,
            frame: RectDTO(x: Int(f.origin.x.rounded()), y: Int(f.origin.y.rounded()), width: Int(f.width.rounded()), height: Int(f.height.rounded())),
            quartzVisibleFrame: RectDTO(x: Int(qv.origin.x.rounded()), y: Int(qv.origin.y.rounded()), width: Int(qv.width.rounded()), height: Int(qv.height.rounded())),
            finderTarget: RectDTO(x: Int(tf.origin.x.rounded()), y: Int(tf.origin.y.rounded()), width: Int(tf.width.rounded()), height: Int(tf.height.rounded())),
            panelTargetSize: [Int(tp.width.rounded()), Int(tp.height.rounded())]
        )
    }

    let runningPID = ProcessSingletonLock.runningDaemonPID()
    let panelSizes = SavePanelManager.readGlobalPanelSizes()
    let savedState: DaemonState? = {
        guard let data = try? Data(contentsOf: AppPaths.stateFile) else { return nil }
        return try? JSONCodec.decoder().decode(DaemonState.self, from: data)
    }()

    let automationStatus = Permissions.checkFinderAutomation(askUser: false)
    let windows = (automationStatus == "authorized") ? finder.listAllFinderWindows() : []

    return StatusReport(
        daemonRunning: runningPID != nil,
        daemonPID: runningPID,
        accessibilityTrusted: Permissions.isAccessibilityTrusted(),
        finderAutomationStatus: automationStatus,
        config: cfg,
        activeScreenName: mainName,
        screens: screenDTOs,
        openFinderWindows: windows,
        globalSavePanelSize: panelSizes.save,
        globalOpenPanelSize: panelSizes.open,
        state: savedState
    )
}

func printUsage() {
    let usage = """
    FinderWindowGuard - 固定 Finder 与保存/打开面板窗口大小并居中

    用法:
      FinderWindowGuard --daemon               以后台守护模式运行（由 launchd 拉起）
      FinderWindowGuard --normalize-now        立即将当前所有常规 Finder 窗口按屏幕 2/3 居中，并同步面板尺寸
      FinderWindowGuard --sync-panels          仅同步全局及非沙盒软件的保存/打开面板默认尺寸
      FinderWindowGuard --prompt-ax            通过后台守护进程触发辅助功能权限注册弹窗
      FinderWindowGuard --prompt-permissions   请求 Finder 自动化与辅助功能权限（弹出系统授权框）
      FinderWindowGuard --status               输出当前屏幕几何、目标尺寸、权限及守护状态 JSON
    """
    print(usage)
}

let args = Set(CommandLine.arguments.dropFirst())
let configStore = ConfigStore()
configStore.ensureDefaultFileExists()

if args.contains("--daemon") {
    let lock = ProcessSingletonLock()
    guard lock.acquire() else {
        Logger.shared.logSync("已有 FinderWindowGuard 守护进程在运行，本次启动退出")
        exit(0)
    }
    let daemon = WindowGuardDaemon()
    daemon.start()
} else if args.contains("--normalize-now") {
    if ProcessSingletonLock.runningDaemonPID() != nil {
        DistributedNotificationCenter.default().postNotificationName(
            GuardNotifications.normalizeNow,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        print("已通知后台 FinderWindowGuard 立即重置并居中访达窗口")
    } else {
        _ = NSApplication.shared
        let cfg = configStore.current().config
        let finder = FinderController()
        let adjusted = finder.normalizeAllOpenWindows(config: cfg, openNewIfEmpty: true, activateFinder: true)
        let syncRes = cfg.syncNavPanelDefaults ? SavePanelManager.syncDefaults(config: cfg) : (panelSizeString: "skipped", updatedDomains: 0)
        Logger.shared.logSync("执行本地 --normalize-now：已居中 Finder 窗口 \(adjusted.count) 个，面板尺寸同步为 \(syncRes.panelSizeString)")
        print("已归位居中 Finder 窗口: \(adjusted.count) 个；下载/保存面板默认尺寸: \(syncRes.panelSizeString)")
    }
} else if args.contains("--sync-panels") {
    _ = NSApplication.shared
    let cfg = configStore.current().config
    let syncRes = SavePanelManager.syncDefaults(config: cfg)
    print("已同步下载/保存面板默认尺寸: \(syncRes.panelSizeString)（更新偏好域 \(syncRes.updatedDomains) 个）")
} else if args.contains("--prompt-ax") {
    if ProcessSingletonLock.runningDaemonPID() != nil {
        DistributedNotificationCenter.default().postNotificationName(
            GuardNotifications.promptAX,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        print("已通知 FinderWindowGuard 发起辅助功能权限注册")
    } else {
        _ = NSApplication.shared
        let ax = Permissions.isAccessibilityTrusted(prompt: true)
        print("Accessibility=\(ax)")
    }
} else if args.contains("--prompt-permissions") {
    _ = NSApplication.shared
    let ax = Permissions.isAccessibilityTrusted(prompt: true)
    let ae = Permissions.checkFinderAutomation(askUser: true)
    print("Accessibility=\(ax), FinderAutomation=\(ae)")
} else if args.contains("--status") {
    _ = NSApplication.shared
    let finder = FinderController()
    let report = buildStatusReport(configStore: configStore, finder: finder)
    if let data = try? JSONCodec.encoder().encode(report),
       let json = String(data: data, encoding: .utf8) {
        print(json)
    }
} else {
    printUsage()
}
