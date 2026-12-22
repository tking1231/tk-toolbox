import Cocoa
import CoreGraphics
import Darwin
import Foundation
import IOKit
import IOKit.ps
import SystemConfiguration

// MARK: - 路径与常量

enum AppPaths {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let supportDir = home.appendingPathComponent("Library/Application Support/ChargeLimitDaemon", isDirectory: true)
    static let configFile = supportDir.appendingPathComponent("config.json")
    static let overrideFile = supportDir.appendingPathComponent("override.json")
    static let stateFile = supportDir.appendingPathComponent("state.json")
    static let pidFile = supportDir.appendingPathComponent("daemon.pid")
    static let lockFile = supportDir.appendingPathComponent(".apply.lock")
    static let logFile = home.appendingPathComponent("Library/Logs/ChargeLimitDaemon.log")
    static let chargingPlist = URL(fileURLWithPath: "/Library/Preferences/com.apple.powerd.charging.plist")
    static let shortcutsBin = "/usr/bin/shortcuts"
    static let osascriptBin = "/usr/bin/osascript"
}

// MARK: - 数据模型

struct DisplayRule: Codable, Equatable {
    var label: String
    var serial: String?
    var productName: String?
}

struct GatewayRule: Codable, Equatable {
    var label: String
    var ip: String?
    var mac: String?
}

struct OfficeRules: Codable, Equatable {
    var displays: [DisplayRule]
    var gateways: [GatewayRule]
}

struct Config: Codable, Equatable {
    var shortcut80: String
    var shortcut100: String
    var leaveDebounceConnectedSeconds: Int
    var leaveDebounceDisconnectedSeconds: Int
    var recheckAfterWakeSeconds: Int
    var recheckAfterPowerConnectSeconds: Int
    var boostExpireHour: Int
    var notifyOnSwitch: Bool
    var officeRules: OfficeRules

    static let defaultConfig = Config(
        shortcut80: "充电上限80%",
        shortcut100: "充电至100%",
        leaveDebounceConnectedSeconds: 15,
        leaveDebounceDisconnectedSeconds: 120,
        recheckAfterWakeSeconds: 8,
        recheckAfterPowerConnectSeconds: 5,
        boostExpireHour: 6,
        notifyOnSwitch: true,
        officeRules: OfficeRules(
            displays: [],
            gateways: []
        )
    )
}

struct OverrideState: Codable, Equatable {
    var enabled: Bool
    var createdAt: Date
    var expiresAt: Date
    var reason: String
}

struct DaemonState: Codable, Equatable {
    var mode: String
    var targetLimit: Int
    var lastAppliedTarget: Int?
    var systemLimit: Int?
    var matchedSignals: [String]
    var updatedAt: Date
}

struct DetectedDisplay {
    var productName: String
    var serial: String
}

struct DetectedGateway {
    var interface: String
    var routerIP: String
    var routerMAC: String
}

struct EnvironmentSnapshot {
    var displays: [DetectedDisplay]
    var gateways: [DetectedGateway]
    var matchedSignals: [String]
    var isInOffice: Bool
    var hasOtherPhysicalNetwork: Bool
    var isOnACPower: Bool
}

// MARK: - 工具函数与日志

enum JSONCodec {
    static let encoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        return enc
    }()

    static let decoder: JSONDecoder = {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dec
    }()
}

final class Logger {
    static let shared = Logger()
    private let queue = DispatchQueue(label: "com.local.ChargeLimitDaemon.logger")
    private let dateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "zh_CN")
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return df
    }()

    private init() {}

    func log(_ message: String, mirrorToStdout: Bool = false) {
        let line = "[\(dateFormatter.string(from: Date()))] \(message)\n"
        if mirrorToStdout {
            fputs(line, stdout)
            fflush(stdout)
        }
        queue.sync {
            ensureSupportAndLogDirs()
            rotateIfNeeded()
            guard let data = line.data(using: .utf8) else { return }
            if FileManager.default.fileExists(atPath: AppPaths.logFile.path) {
                if let handle = try? FileHandle(forWritingTo: AppPaths.logFile) {
                    _ = try? handle.seekToEnd()
                    try? handle.write(contentsOf: data)
                    try? handle.close()
                }
            } else {
                try? data.write(to: AppPaths.logFile, options: .atomic)
            }
        }
    }

    private func rotateIfNeeded() {
        let path = AppPaths.logFile.path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attrs[.size] as? NSNumber,
              size.int64Value > 1_048_576 else {
            return
        }
        guard let handle = FileHandle(forReadingAtPath: path) else { return }
        defer { try? handle.close() }
        let keepBytes: UInt64 = 262_144
        let total = UInt64(size.int64Value)
        if total > keepBytes {
            try? handle.seek(toOffset: total - keepBytes)
        }
        let tail = handle.readDataToEndOfFile()
        var trimmed = tail
        if let newlineIdx = tail.firstIndex(of: 0x0A) {
            trimmed = tail.suffix(from: tail.index(after: newlineIdx))
        }
        try? trimmed.write(to: AppPaths.logFile, options: .atomic)
    }
}

func ensureSupportAndLogDirs() {
    let fm = FileManager.default
    try? fm.createDirectory(at: AppPaths.supportDir, withIntermediateDirectories: true)
    try? fm.createDirectory(at: AppPaths.logFile.deletingLastPathComponent(), withIntermediateDirectories: true)
}

func normalizeMAC(_ mac: String) -> String {
    let trimmed = mac.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !trimmed.isEmpty else { return "" }
    let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
    guard parts.count == 6 else { return trimmed }
    return parts.map { part in
        let s = String(part)
        return s.count == 1 ? "0\(s)" : s
    }.joined(separator: ":")
}

func formatShortDateTime(_ date: Date) -> String {
    let df = DateFormatter()
    df.locale = Locale(identifier: "zh_CN")
    df.dateFormat = "MM-dd HH:mm"
    return df.string(from: date)
}

func loadOrInitConfig() -> Config {
    ensureSupportAndLogDirs()
    if FileManager.default.fileExists(atPath: AppPaths.configFile.path) {
        do {
            let data = try Data(contentsOf: AppPaths.configFile)
            return try JSONCodec.decoder.decode(Config.self, from: data)
        } catch {
            Logger.shared.log("读取 config.json 失败，回退默认配置：\(error)")
            return Config.defaultConfig
        }
    } else {
        let cfg = Config.defaultConfig
        if let data = try? JSONCodec.encoder.encode(cfg) {
            try? data.write(to: AppPaths.configFile, options: .atomic)
        }
        return cfg
    }
}

func loadOverride() -> OverrideState? {
    guard FileManager.default.fileExists(atPath: AppPaths.overrideFile.path) else {
        return nil
    }
    do {
        let data = try Data(contentsOf: AppPaths.overrideFile)
        return try JSONCodec.decoder.decode(OverrideState.self, from: data)
    } catch {
        Logger.shared.log("读取 override.json 失败，将清理损坏文件：\(error)")
        try? FileManager.default.removeItem(at: AppPaths.overrideFile)
        return nil
    }
}

func saveOverride(_ state: OverrideState) throws {
    ensureSupportAndLogDirs()
    let data = try JSONCodec.encoder.encode(state)
    try data.write(to: AppPaths.overrideFile, options: .atomic)
}

func removeOverrideIfExists() {
    if FileManager.default.fileExists(atPath: AppPaths.overrideFile.path) {
        try? FileManager.default.removeItem(at: AppPaths.overrideFile)
    }
}

func loadDaemonState() -> DaemonState? {
    guard let data = try? Data(contentsOf: AppPaths.stateFile) else { return nil }
    return try? JSONCodec.decoder.decode(DaemonState.self, from: data)
}

func saveDaemonState(_ state: DaemonState) {
    ensureSupportAndLogDirs()
    if let data = try? JSONCodec.encoder.encode(state) {
        try? data.write(to: AppPaths.stateFile, options: .atomic)
    }
}

func computeNextBoostExpiry(expireHour: Int, now: Date = Date()) -> Date {
    let cal = Calendar.current
    let hour = cal.component(.hour, from: now)
    let clampedHour = max(0, min(23, expireHour))
    if hour >= clampedHour {
        // 正常白天/晚上开启 -> 过期时间为明天 expireHour:00
        let startOfToday = cal.startOfDay(for: now)
        let tomorrow = cal.date(byAdding: .day, value: 1, to: startOfToday) ?? now.addingTimeInterval(86400)
        return cal.date(bySettingHour: clampedHour, minute: 0, second: 0, of: tomorrow) ?? now.addingTimeInterval(86400)
    } else {
        // 凌晨 00:00~(expireHour-1):59 开启 -> 过期时间为当天 18:00（至少保留充足充满窗口）
        let fallbackHour = min(23, clampedHour + 12)
        return cal.date(bySettingHour: fallbackHour, minute: 0, second: 0, of: now) ?? now.addingTimeInterval(43200)
    }
}

// MARK: - 环境指纹采集

enum EnvironmentDetector {
    private static let virtualInterfacePrefixes = [
        "utun", "lo", "awdl", "llw", "bridge", "ipsec", "ppp", "gif", "stf", "anpi", "ap", "feth", "vmenet"
    ]

    static func detectExternalDisplays() -> [DetectedDisplay] {
        var result: [DetectedDisplay] = []
        var iterator: io_iterator_t = 0
        guard let matching = IOServiceMatching("IOMobileFramebufferShim") else {
            return result
        }
        let kr = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator)
        guard kr == KERN_SUCCESS else {
            return result
        }
        defer { IOObjectRelease(iterator) }

        while true {
            let service = IOIteratorNext(iterator)
            if service == 0 { break }
            defer { IOObjectRelease(service) }

            var propsRef: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(service, &propsRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let dict = propsRef?.takeRetainedValue() as? [String: Any] else {
                continue
            }

            let isExternal: Bool
            if let b = dict["external"] as? Bool {
                isExternal = b
            } else if let n = dict["external"] as? NSNumber {
                isExternal = n.boolValue
            } else {
                isExternal = false
            }
            guard isExternal else { continue }

            guard let displayAttrs = dict["DisplayAttributes"] as? [String: Any],
                  let productAttrs = displayAttrs["ProductAttributes"] as? [String: Any] else {
                continue
            }

            let productName = (productAttrs["ProductName"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)

            var serial = (productAttrs["AlphanumericSerialNumber"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if serial.isEmpty, let numSerial = productAttrs["SerialNumber"] as? NSNumber {
                serial = numSerial.stringValue
            }

            if !productName.isEmpty || !serial.isEmpty {
                result.append(DetectedDisplay(productName: productName, serial: serial))
            }
        }
        return result
    }

    static func detectPhysicalGateways() -> [DetectedGateway] {
        var result: [DetectedGateway] = []
        guard let store = SCDynamicStoreCreate(nil, "com.local.ChargeLimitDaemon.net" as CFString, nil, nil),
              let keys = SCDynamicStoreCopyKeyList(store, "State:/Network/Service/.*/IPv4" as CFString) as? [String] else {
            return result
        }

        for key in keys {
            guard let dict = SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any] else {
                continue
            }
            let iface = ((dict["ConfirmedInterfaceName"] as? String)
                ?? (dict["InterfaceName"] as? String)
                ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !iface.isEmpty else { continue }
            let lowerIface = iface.lowercased()
            if virtualInterfacePrefixes.contains(where: { lowerIface.hasPrefix($0) }) {
                continue
            }

            let routerIP = ((dict["Router"] as? String)
                ?? (dict["ARPResolvedIPAddress"] as? String)
                ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !routerIP.isEmpty else { continue }

            var rawMAC = (dict["ARPResolvedHardwareAddress"] as? String) ?? ""
            if rawMAC.isEmpty, let sig = dict["NetworkSignature"] as? String {
                if let range = sig.range(of: #"IPv4\.RouterHardwareAddress=([^;]+)"#, options: .regularExpression) {
                    let matched = String(sig[range])
                    if let eqIdx = matched.firstIndex(of: "=") {
                        rawMAC = String(matched[matched.index(after: eqIdx)...])
                    }
                }
            }
            let routerMAC = normalizeMAC(rawMAC)
            result.append(DetectedGateway(interface: iface, routerIP: routerIP, routerMAC: routerMAC))
        }
        return result
    }

    static func isOnACPower() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            return false
        }
        let type = IOPSGetProvidingPowerSourceType(info).takeUnretainedValue() as String
        return type == (kIOPSACPowerValue as String)
    }

    static func capture(config: Config) -> EnvironmentSnapshot {
        let displays = detectExternalDisplays()
        let gateways = detectPhysicalGateways()
        let onAC = isOnACPower()

        var matchedSignals: [String] = []

        for d in displays {
            for rule in config.officeRules.displays {
                let ruleSerial = (rule.serial ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let ruleProd = (rule.productName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

                var hit = false
                if !ruleSerial.isEmpty {
                    hit = d.serial.caseInsensitiveCompare(ruleSerial) == .orderedSame
                } else if !ruleProd.isEmpty {
                    hit = d.productName.caseInsensitiveCompare(ruleProd) == .orderedSame
                }
                if hit {
                    matchedSignals.append("显示器[\(rule.label): \(d.productName)/\(d.serial)]")
                }
            }
        }

        var matchedGatewayInterfaces = Set<String>()
        for g in gateways {
            for rule in config.officeRules.gateways {
                let ruleIP = (rule.ip ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let ruleMAC = normalizeMAC(rule.mac ?? "")
                guard !ruleIP.isEmpty || !ruleMAC.isEmpty else { continue }

                let ipOK = ruleIP.isEmpty || g.routerIP == ruleIP
                let macOK = ruleMAC.isEmpty || (!g.routerMAC.isEmpty && g.routerMAC == ruleMAC)
                if ipOK && macOK {
                    matchedSignals.append("网络[\(rule.label): \(g.interface) -> \(g.routerIP) (\(g.routerMAC))]")
                    matchedGatewayInterfaces.insert(g.interface)
                }
            }
        }

        let hasOtherPhysicalNetwork = gateways.contains { g in
            !matchedGatewayInterfaces.contains(g.interface) && !g.routerIP.isEmpty && !g.routerMAC.isEmpty
        }

        return EnvironmentSnapshot(
            displays: displays,
            gateways: gateways,
            matchedSignals: matchedSignals,
            isInOffice: !matchedSignals.isEmpty,
            hasOtherPhysicalNetwork: hasOtherPhysicalNetwork,
            isOnACPower: onAC
        )
    }
}

// MARK: - 读取系统真实充电上限

func extractArchiverUIDIndex(_ obj: Any) -> Int? {
    let desc = String(describing: obj)
    guard desc.contains("CFKeyedArchiverUID") else { return nil }
    guard let regex = try? NSRegularExpression(pattern: #"value\s*=\s*(\d+)"#),
          let match = regex.firstMatch(in: desc, range: NSRange(desc.startIndex..., in: desc)),
          match.numberOfRanges > 1,
          let range = Range(match.range(at: 1), in: desc) else {
        return nil
    }
    return Int(desc[range])
}

func resolveArchiverString(_ obj: Any?, objects: [Any]) -> String? {
    guard let obj = obj else { return nil }
    if let s = obj as? String {
        return s
    }
    if let idx = extractArchiverUIDIndex(obj), idx >= 0, idx < objects.count {
        return objects[idx] as? String
    }
    return nil
}

func readSystemChargeLimit() -> Int? {
    guard let outerData = try? Data(contentsOf: AppPaths.chargingPlist),
          let outerPlist = try? PropertyListSerialization.propertyList(from: outerData, options: [], format: nil) as? [String: Any],
          let policiesData = outerPlist["policies"] as? Data,
          let innerPlist = try? PropertyListSerialization.propertyList(from: policiesData, options: [], format: nil) as? [String: Any],
          let objects = innerPlist["$objects"] as? [Any] else {
        return nil
    }

    for item in objects {
        guard let dict = item as? [String: Any] else { continue }
        guard let limitNum = dict["soclimit"] as? NSNumber else { continue }
        let terminated = (dict["terminated"] as? NSNumber)?.boolValue ?? false
        if terminated { continue }
        if let reason = resolveArchiverString(dict["reason"], objects: objects),
           reason == "manualChargeLimit" {
            return limitNum.intValue
        }
    }
    return 100
}

/// 综合 AC 供电状态与持久化设定记忆，判断当前真实生效的充电上限：
/// - 未接外部电源时，PowerUIAgent 不会向 powerd 挂载策略（charging.plist 恒为空），必须以持久化记忆的 lastAppliedTarget 为准；
/// - 刚插上电源前 12 秒内，PowerUIAgent 挂载旧策略存在约 8 秒延迟，若 plist 暂为空但记忆为 80%，不能误判为已是 100%。
func effectiveCurrentChargeLimit(isOnACPower: Bool, justConnectedACWithinWindow: Bool = false) -> Int? {
    let plistLimit = readSystemChargeLimit()
    if let plistLimit = plistLimit, plistLimit < 100 {
        return plistLimit
    }
    let remembered = loadDaemonState()?.lastAppliedTarget
    if !isOnACPower {
        return remembered
    }
    if justConnectedACWithinWindow, let rem = remembered, rem < 100 {
        return rem
    }
    return plistLimit ?? remembered
}

// MARK: - 快捷指令调用与系统通知

final class FileLock {
    private var fd: Int32 = -1

    init?(path: String) {
        ensureSupportAndLogDirs()
        fd = open(path, O_CREAT | O_RDWR, 0o644)
        if fd < 0 { return nil }
        if flock(fd, LOCK_EX) != 0 {
            close(fd)
            fd = -1
            return nil
        }
    }

    func unlock() {
        if fd >= 0 {
            flock(fd, LOCK_UN)
            close(fd)
            fd = -1
        }
    }

    deinit {
        unlock()
    }
}

func sendNotification(title: String, body: String, sound: String? = "Glass", wait: Bool = false) {
    let work = {
        let escTitle = title.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let escBody = body.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        var script = "display notification \"\(escBody)\" with title \"\(escTitle)\""
        if let sound = sound, !sound.isEmpty {
            let escSound = sound.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            script += " sound name \"\(escSound)\""
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: AppPaths.osascriptBin)
        proc.arguments = ["-e", script]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
        proc.waitUntilExit()
    }
    if wait {
        work()
    } else {
        DispatchQueue.global(qos: .utility).async(execute: work)
    }
}

func runShortcut(named name: String, timeoutSeconds: TimeInterval = 25) -> (ok: Bool, output: String) {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: AppPaths.shortcutsBin)
    proc.arguments = ["run", name]
    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardOutput = outPipe
    proc.standardError = errPipe

    let doneSem = DispatchSemaphore(value: 0)
    proc.terminationHandler = { _ in
        doneSem.signal()
    }

    do {
        try proc.run()
    } catch {
        return (false, "启动 shortcuts 失败：\(error)")
    }

    if doneSem.wait(timeout: .now() + timeoutSeconds) == .timedOut {
        proc.terminate()
        return (false, "执行快捷指令「\(name)」超时（>\(Int(timeoutSeconds))s）")
    }

    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    let outStr = String(data: outData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let errStr = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let combined = [outStr, errStr].filter { !$0.isEmpty }.joined(separator: " | ")
    return (proc.terminationStatus == 0, combined)
}

@discardableResult
func applyChargeLimitLocked(
    target: Int,
    mode: String,
    matchedSignals: [String],
    reason: String,
    config: Config,
    justConnectedACWithinWindow: Bool = false,
    sendUserNotice: Bool = true
) -> Bool {
    let onAC = EnvironmentDetector.isOnACPower()
    let current = effectiveCurrentChargeLimit(isOnACPower: onAC, justConnectedACWithinWindow: justConnectedACWithinWindow)
    if current == target {
        saveDaemonState(DaemonState(
            mode: mode,
            targetLimit: target,
            lastAppliedTarget: target,
            systemLimit: onAC ? readSystemChargeLimit() : target,
            matchedSignals: matchedSignals,
            updatedAt: Date()
        ))
        Logger.shared.log("跳过切换：当前有效上限已是 \(target)%（AC=\(onAC)，模式：\(mode)，原因：\(reason)）")
        return true
    }

    let shortcutName = (target <= 80) ? config.shortcut80 : config.shortcut100
    Logger.shared.log("开始切换充电上限：\(current.map(String.init) ?? "未知")% -> \(target)%（AC=\(onAC)，调用「\(shortcutName)」，原因：\(reason)）")
    let res = runShortcut(named: shortcutName)
    if !res.ok {
        Logger.shared.log("调用快捷指令「\(shortcutName)」失败：\(res.output)")
        return false
    }

    var after: Int? = nil
    if onAC {
        // 接通电源时，powerd 刷写 com.apple.powerd.charging.plist 有数秒异步延迟，轮询最多 10 秒确认落盘
        after = readSystemChargeLimit()
        for _ in 0..<20 {
            if after == target { break }
            Thread.sleep(forTimeInterval: 0.5)
            after = readSystemChargeLimit()
        }
        Logger.shared.log("切换完成（AC供电）：目标 \(target)%，系统实测 \(after.map(String.init) ?? "未知")%")
    } else {
        // 电池供电时 PowerUIAgent 不向 powerd 挂载策略（plist 恒为空），快捷指令成功即视为已写入系统偏好
        after = target
        Logger.shared.log("切换完成（电池供电）：已向系统下发目标 \(target)%（插电后自动激活）")
    }

    saveDaemonState(DaemonState(
        mode: mode,
        targetLimit: target,
        lastAppliedTarget: target,
        systemLimit: after,
        matchedSignals: matchedSignals,
        updatedAt: Date()
    ))

    if sendUserNotice && config.notifyOnSwitch {
        let actualText = onAC ? (after.map { "\($0)%" } ?? "已下发") : "电池模式已预设 \(target)%"
        let modeDesc: String
        switch mode {
        case "office_80": modeDesc = "公司模式已自动生效（\(actualText)）"
        case "boost_100": modeDesc = "今日临时充满已生效（\(actualText)）"
        default: modeDesc = "外出/居家模式已自动生效（\(actualText)）"
        }
        sendNotification(title: "充电上限已设为 \(target)%", body: modeDesc, sound: "Glass")
    }
    return onAC ? (after == target || after == nil) : true
}

@discardableResult
func applyChargeLimit(
    target: Int,
    mode: String,
    matchedSignals: [String],
    reason: String,
    config: Config,
    justConnectedACWithinWindow: Bool = false,
    sendUserNotice: Bool = true
) -> Bool {
    let lock = FileLock(path: AppPaths.lockFile.path)
    defer { lock?.unlock() }
    return applyChargeLimitLocked(
        target: target,
        mode: mode,
        matchedSignals: matchedSignals,
        reason: reason,
        config: config,
        justConnectedACWithinWindow: justConnectedACWithinWindow,
        sendUserNotice: sendUserNotice
    )
}

// MARK: - 守护进程

final class DaemonRunner {
    private var config: Config
    private var leaveDebounceTimer: Timer?
    private var leaveDebounceTargetFireDate: Date?
    private var delayedRecheckTimer: Timer?
    private var secondPowerRecheckTimer: Timer?
    private var displayDebounceTimer: Timer?
    private var chargingPlistDebounceTimer: Timer?
    private var overrideExpiryTimer: Timer?
    private var dailySanityTimer: Timer?
    private var lastACPowerState: Bool = false
    private var lastACConnectDate: Date?
    private var isSystemAsleep: Bool = false
    private var isDisplayAsleep: Bool = false

    private var networkStore: SCDynamicStore?
    private var networkRunLoopSource: CFRunLoopSource?
    private var powerRunLoopSource: CFRunLoopSource?
    private var dirMonitorSource: DispatchSourceFileSystemObject?
    private var dirFD: Int32 = -1
    private var chargingPlistSource: DispatchSourceFileSystemObject?
    private var chargingPlistFD: Int32 = -1
    private var sigusr1Source: DispatchSourceSignal?
    private var sigtermSource: DispatchSourceSignal?
    private var sigintSource: DispatchSourceSignal?

    private var lastConfigMTime: Date?
    private var lastOverrideMTime: Date?
    private var lastOverrideExists: Bool = false

    init() {
        self.config = loadOrInitConfig()
        self.lastACPowerState = EnvironmentDetector.isOnACPower()
        self.lastConfigMTime = Self.fileMTime(AppPaths.configFile.path)
        self.lastOverrideExists = FileManager.default.fileExists(atPath: AppPaths.overrideFile.path)
        self.lastOverrideMTime = Self.fileMTime(AppPaths.overrideFile.path)
    }

    private static func fileMTime(_ path: String) -> Date? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        return attrs[.modificationDate] as? Date
    }

    func run() {
        ensureSupportAndLogDirs()
        writePIDFile()
        Logger.shared.log("ChargeLimitDaemon 启动（PID=\(getpid())）")

        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        setupNetworkObserver()
        setupPowerObserver()
        setupDisplayObserver()
        setupWakeObserver()
        setupDirectoryObserver()
        setupChargingPlistObserver()
        setupSignals()
        scheduleDailySanityTimer()

        evaluateNow(triggerSource: "守护进程启动")
        app.run()
    }

    private func writePIDFile() {
        try? "\(getpid())\n".write(to: AppPaths.pidFile, atomically: true, encoding: .utf8)
    }

    private func cleanupAndExit() {
        Logger.shared.log("ChargeLimitDaemon 收到退出信号，正在停止")
        try? FileManager.default.removeItem(at: AppPaths.pidFile)
        if let src = networkRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
        }
        if let src = powerRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
        }
        if dirFD >= 0 {
            dirMonitorSource?.cancel()
        }
        if chargingPlistFD >= 0 {
            chargingPlistSource?.cancel()
        }
        exit(0)
    }

    private func setupNetworkObserver() {
        var context = SCDynamicStoreContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let callback: SCDynamicStoreCallBack = { _, _, info in
            guard let info = info else { return }
            let runner = Unmanaged<DaemonRunner>.fromOpaque(info).takeUnretainedValue()
            DispatchQueue.main.async {
                runner.evaluateNow(triggerSource: "网络配置变更")
            }
        }
        guard let store = SCDynamicStoreCreate(nil, "com.local.ChargeLimitDaemon" as CFString, callback, &context) else {
            Logger.shared.log("警告：创建 SCDynamicStore 失败")
            return
        }
        let patterns = ["State:/Network/Service/.*/IPv4", "State:/Network/Global/IPv4"] as CFArray
        SCDynamicStoreSetNotificationKeys(store, nil, patterns)
        if let rls = SCDynamicStoreCreateRunLoopSource(nil, store, 0) {
            CFRunLoopAddSource(CFRunLoopGetMain(), rls, .commonModes)
            self.networkStore = store
            self.networkRunLoopSource = rls
        }
    }

    private func setupPowerObserver() {
        let context = Unmanaged.passUnretained(self).toOpaque()
        let callback: IOPowerSourceCallbackType = { context in
            guard let context = context else { return }
            let runner = Unmanaged<DaemonRunner>.fromOpaque(context).takeUnretainedValue()
            DispatchQueue.main.async {
                runner.handlePowerChange()
            }
        }
        if let src = IOPSNotificationCreateRunLoopSource(callback, context)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
            self.powerRunLoopSource = src
        }
    }

    private func isWithinACConnectWindow() -> Bool {
        guard let connectDate = lastACConnectDate else { return false }
        return Date().timeIntervalSince(connectDate) < 15.0
    }

    private func handlePowerChange() {
        let nowAC = EnvironmentDetector.isOnACPower()
        if !lastACPowerState && nowAC {
            lastACPowerState = true
            lastACConnectDate = Date()
            let firstDelay = TimeInterval(max(2, config.recheckAfterPowerConnectSeconds))
            let secondDelay: TimeInterval = max(firstDelay + 7, 12)
            Logger.shared.log("检测到接通外部电源，将在 \(Int(firstDelay))s 与 \(Int(secondDelay))s 后复核充电上限")
            scheduleDelayedRecheck(after: firstDelay, reason: "插电后首次复核")
            secondPowerRecheckTimer?.invalidate()
            secondPowerRecheckTimer = Timer.scheduledTimer(withTimeInterval: secondDelay, repeats: false) { [weak self] _ in
                self?.evaluateNow(triggerSource: "插电后二次复核（防 PowerUIAgent 延迟挂载）")
            }
        } else {
            lastACPowerState = nowAC
        }
    }

    private func isInDarkWakeOrAsleep() -> Bool {
        if isSystemAsleep || isDisplayAsleep {
            return true
        }
        return CGDisplayIsAsleep(CGMainDisplayID()) != 0
    }

    private func setupDisplayObserver() {
        let context = Unmanaged.passUnretained(self).toOpaque()
        let callback: CGDisplayReconfigurationCallBack = { _, flags, userInfo in
            guard !flags.contains(.beginConfigurationFlag), let userInfo = userInfo else { return }
            let runner = Unmanaged<DaemonRunner>.fromOpaque(userInfo).takeUnretainedValue()
            DispatchQueue.main.async {
                runner.scheduleDisplayChangedEvaluate()
            }
        }
        CGDisplayRegisterReconfigurationCallback(callback, context)
    }

    private func scheduleDisplayChangedEvaluate() {
        displayDebounceTimer?.invalidate()
        displayDebounceTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: false) { [weak self] _ in
            self?.evaluateNow(triggerSource: "外接显示器变更")
        }
    }

    private func setupWakeObserver() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            self.isSystemAsleep = true
            self.cancelLeaveDebounce()
            self.delayedRecheckTimer?.invalidate()
            self.delayedRecheckTimer = nil
            self.secondPowerRecheckTimer?.invalidate()
            self.secondPowerRecheckTimer = nil
            Logger.shared.log("系统进入休眠，暂停离开判定")
        }

        nc.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            self.isSystemAsleep = false
            self.isDisplayAsleep = false
            let delay = TimeInterval(max(1, self.config.recheckAfterWakeSeconds))
            Logger.shared.log("系统亮屏唤醒，\(Int(delay)) 秒后检测环境")
            self.scheduleDelayedRecheck(after: delay, reason: "系统唤醒后复核")
            self.scheduleDailySanityTimer()
        }

        nc.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.isDisplayAsleep = true
        }

        nc.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            self.isDisplayAsleep = false
            self.isSystemAsleep = false
            self.scheduleDelayedRecheck(after: 3, reason: "屏幕亮起后复核")
        }
    }

    private func setupDirectoryObserver() {
        dirFD = open(AppPaths.supportDir.path, O_EVTONLY)
        guard dirFD >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: dirFD, eventMask: .write, queue: .main)
        src.setEventHandler { [weak self] in
            self?.handleSupportDirChanged()
        }
        src.setCancelHandler { [weak self] in
            if let fd = self?.dirFD, fd >= 0 {
                close(fd)
                self?.dirFD = -1
            }
        }
        src.resume()
        self.dirMonitorSource = src
    }

    private func handleSupportDirChanged() {
        let newCfgMTime = Self.fileMTime(AppPaths.configFile.path)
        let newOvExists = FileManager.default.fileExists(atPath: AppPaths.overrideFile.path)
        let newOvMTime = Self.fileMTime(AppPaths.overrideFile.path)

        var changed = false
        if newCfgMTime != lastConfigMTime {
            lastConfigMTime = newCfgMTime
            config = loadOrInitConfig()
            Logger.shared.log("检测到 config.json 更新，已热加载配置")
            changed = true
        }
        if newOvExists != lastOverrideExists || newOvMTime != lastOverrideMTime {
            lastOverrideExists = newOvExists
            lastOverrideMTime = newOvMTime
            Logger.shared.log("检测到 override.json 状态变更（存在=\(newOvExists)）")
            changed = true
        }

        if changed {
            evaluateNow(triggerSource: "配置或临时充满状态变更")
        }
    }

    private func setupChargingPlistObserver() {
        chargingPlistSource?.cancel()
        chargingPlistSource = nil
        chargingPlistFD = open(AppPaths.chargingPlist.path, O_EVTONLY)
        guard chargingPlistFD >= 0 else { return }

        let mask: DispatchSource.FileSystemEvent = [.write, .delete, .rename, .attrib]
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: chargingPlistFD, eventMask: mask, queue: .main)
        let capturedFD = chargingPlistFD
        src.setEventHandler { [weak self] in
            guard let self = self else { return }
            let flags = src.data
            if flags.contains(.delete) || flags.contains(.rename) {
                // powerd 通过原子 rename 替换 plist，需延迟重新挂载新 inode
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                    self?.setupChargingPlistObserver()
                    self?.handleChargingPlistChanged()
                }
            } else {
                self.handleChargingPlistChanged()
            }
        }
        src.setCancelHandler {
            if capturedFD >= 0 {
                close(capturedFD)
            }
        }
        src.resume()
        self.chargingPlistSource = src
    }

    private func handleChargingPlistChanged() {
        chargingPlistDebounceTimer?.invalidate()
        chargingPlistDebounceTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            guard EnvironmentDetector.isOnACPower() else { return }
            let snapshot = EnvironmentDetector.capture(config: self.config)
            let activeOv = self.activeValidOverride()
            if !snapshot.isInOffice && activeOv == nil && self.isInDarkWakeOrAsleep() {
                Logger.shared.log("处于休眠/暗唤醒期间且未命中公司指纹，跳过向 100% 纠偏（等待亮屏唤醒后再复核）")
                return
            }
            let expectedTarget: Int
            if activeOv != nil {
                expectedTarget = 100
            } else if snapshot.isInOffice {
                expectedTarget = 80
            } else {
                expectedTarget = 100
            }
            if let actual = readSystemChargeLimit(), actual != expectedTarget {
                Logger.shared.log("监测到系统 charging.plist 变为 \(actual)%（与期望 \(expectedTarget)% 不符），触发自动纠偏")
                self.evaluateNow(triggerSource: "系统充电策略变动纠偏")
            }
        }
    }

    private func setupSignals() {
        signal(SIGUSR1, SIG_IGN)
        let usr1 = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        usr1.setEventHandler { [weak self] in
            guard let self = self else { return }
            self.config = loadOrInitConfig()
            self.evaluateNow(triggerSource: "收到 SIGUSR1 同步指令")
        }
        usr1.resume()
        self.sigusr1Source = usr1

        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler { [weak self] in
            self?.cleanupAndExit()
        }
        term.resume()
        self.sigtermSource = term

        signal(SIGINT, SIG_IGN)
        let intr = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intr.setEventHandler { [weak self] in
            self?.cleanupAndExit()
        }
        intr.resume()
        self.sigintSource = intr
    }

    private func scheduleDelayedRecheck(after seconds: TimeInterval, reason: String) {
        delayedRecheckTimer?.invalidate()
        delayedRecheckTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            self?.evaluateNow(triggerSource: reason)
        }
    }

    private func scheduleOverrideExpiryTimer(expiresAt: Date?) {
        overrideExpiryTimer?.invalidate()
        overrideExpiryTimer = nil
        guard let expiresAt = expiresAt else { return }
        let interval = max(1, expiresAt.timeIntervalSinceNow + 1)
        overrideExpiryTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            self?.evaluateNow(triggerSource: "临时充满到期")
        }
    }

    private func scheduleDailySanityTimer() {
        dailySanityTimer?.invalidate()
        let now = Date()
        let cal = Calendar.current
        var next = cal.date(bySettingHour: 6, minute: 5, second: 0, of: now) ?? now.addingTimeInterval(86400)
        if next <= now {
            next = cal.date(byAdding: .day, value: 1, to: next) ?? now.addingTimeInterval(86400)
        }
        dailySanityTimer = Timer.scheduledTimer(withTimeInterval: max(60, next.timeIntervalSinceNow), repeats: false) { [weak self] _ in
            self?.evaluateNow(triggerSource: "每日 06:05 兜底巡检")
            self?.scheduleDailySanityTimer()
        }
    }

    private func activeValidOverride() -> OverrideState? {
        guard let ov = loadOverride(), ov.enabled else {
            scheduleOverrideExpiryTimer(expiresAt: nil)
            return nil
        }
        if ov.expiresAt <= Date() {
            Logger.shared.log("今日临时充满已到期（原截止 \(formatShortDateTime(ov.expiresAt))），自动清除并恢复策略")
            removeOverrideIfExists()
            lastOverrideExists = false
            lastOverrideMTime = nil
            scheduleOverrideExpiryTimer(expiresAt: nil)
            return nil
        }
        scheduleOverrideExpiryTimer(expiresAt: ov.expiresAt)
        return ov
    }

    private func cancelLeaveDebounce() {
        leaveDebounceTimer?.invalidate()
        leaveDebounceTimer = nil
        leaveDebounceTargetFireDate = nil
    }

    private func evaluateNow(triggerSource: String) {
        let snapshot = EnvironmentDetector.capture(config: config)
        let activeOverride = activeValidOverride()
        let silentNotice = (triggerSource == "配置或临时充满状态变更" || triggerSource == "收到 SIGUSR1 同步指令")
        let inACWindow = isWithinACConnectWindow()

        if snapshot.isInOffice {
            if leaveDebounceTimer != nil {
                Logger.shared.log("重新检测到公司环境，取消离开防抖定时器")
                cancelLeaveDebounce()
            }
            if let ov = activeOverride {
                applyChargeLimit(
                    target: 100,
                    mode: "boost_100",
                    matchedSignals: snapshot.matchedSignals,
                    reason: "\(triggerSource) - 临时充满生效至 \(formatShortDateTime(ov.expiresAt))",
                    config: config,
                    justConnectedACWithinWindow: inACWindow,
                    sendUserNotice: !silentNotice
                )
            } else {
                applyChargeLimit(
                    target: 80,
                    mode: "office_80",
                    matchedSignals: snapshot.matchedSignals,
                    reason: "\(triggerSource) - 命中公司指纹：\(snapshot.matchedSignals.joined(separator: ", "))",
                    config: config,
                    justConnectedACWithinWindow: inACWindow,
                    sendUserNotice: !silentNotice
                )
            }
            return
        }

        // 未命中任何公司指纹
        if let ov = activeOverride {
            // 临时充满开启期间先保持 100%，但仍跑防抖以便真出差离开公司后自动清理 override
            applyChargeLimit(
                target: 100,
                mode: "boost_100",
                matchedSignals: [],
                reason: "\(triggerSource) - 临时充满生效中",
                config: config,
                justConnectedACWithinWindow: inACWindow,
                sendUserNotice: false
            )
            _ = ov
        }

        let currentEffective = effectiveCurrentChargeLimit(
            isOnACPower: snapshot.isOnACPower,
            justConnectedACWithinWindow: inACWindow
        )
        if currentEffective == 100 && activeOverride == nil {
            cancelLeaveDebounce()
            saveDaemonState(DaemonState(
                mode: "away_100",
                targetLimit: 100,
                lastAppliedTarget: 100,
                systemLimit: snapshot.isOnACPower ? readSystemChargeLimit() : 100,
                matchedSignals: [],
                updatedAt: Date()
            ))
            return
        }

        if isInDarkWakeOrAsleep() && activeOverride == nil {
            cancelLeaveDebounce()
            Logger.shared.log("处于休眠/暗唤醒或熄屏期间，暂不判定离开公司（触发源：\(triggerSource)）")
            return
        }

        let debounceSeconds = TimeInterval(
            snapshot.hasOtherPhysicalNetwork
                ? max(1, config.leaveDebounceConnectedSeconds)
                : max(1, config.leaveDebounceDisconnectedSeconds)
        )
        let desiredFire = Date().addingTimeInterval(debounceSeconds)

        if let existingFire = leaveDebounceTargetFireDate, existingFire <= desiredFire + 1 {
            // 已有更早或相当的防抖定时器在等待，不推迟它
            return
        }

        leaveDebounceTimer?.invalidate()
        leaveDebounceTargetFireDate = desiredFire
        Logger.shared.log("未检测到公司环境（有其他物理网络=\(snapshot.hasOtherPhysicalNetwork)），\(Int(debounceSeconds)) 秒后确认离开公司（触发源：\(triggerSource)）")
        leaveDebounceTimer = Timer.scheduledTimer(withTimeInterval: debounceSeconds, repeats: false) { [weak self] _ in
            self?.confirmAwayAndSwitch()
        }
    }

    private func confirmAwayAndSwitch() {
        leaveDebounceTimer = nil
        leaveDebounceTargetFireDate = nil

        let snapshot = EnvironmentDetector.capture(config: config)
        if snapshot.isInOffice {
            Logger.shared.log("防抖结束前重新命中公司指纹，保持公司策略")
            evaluateNow(triggerSource: "防抖复核命中公司")
            return
        }
        if isInDarkWakeOrAsleep() && activeValidOverride() == nil {
            Logger.shared.log("防抖结束时系统已休眠/熄屏，暂不判定离开公司")
            return
        }

        if loadOverride() != nil {
            Logger.shared.log("已确认离开公司进入外出/出差模式，自动清除今日临时充满标记")
            removeOverrideIfExists()
            lastOverrideExists = false
            lastOverrideMTime = nil
            scheduleOverrideExpiryTimer(expiresAt: nil)
        }

        applyChargeLimit(
            target: 100,
            mode: "away_100",
            matchedSignals: [],
            reason: "防抖确认已离开公司",
            config: config
        )
    }
}

// MARK: - CLI 命令处理

func notifyRunningDaemon() {
    guard let pidStr = try? String(contentsOf: AppPaths.pidFile, encoding: .utf8)
        .trimmingCharacters(in: .whitespacesAndNewlines),
          let pid = pid_t(pidStr), pid > 0 else {
        return
    }
    if kill(pid, 0) == 0 {
        kill(pid, SIGUSR1)
    }
}

func isDaemonRunning() -> (running: Bool, pid: pid_t?) {
    guard let pidStr = try? String(contentsOf: AppPaths.pidFile, encoding: .utf8)
        .trimmingCharacters(in: .whitespacesAndNewlines),
          let pid = pid_t(pidStr), pid > 0 else {
        return (false, nil)
    }
    return (kill(pid, 0) == 0, pid)
}

func printEnv() {
    let config = loadOrInitConfig()
    let snap = EnvironmentDetector.capture(config: config)
    print("电源状态: \(snap.isOnACPower ? "外接供电 (AC)" : "电池供电")")
    print("外接显示器 (\(snap.displays.count)):")
    if snap.displays.isEmpty {
        print("  (无)")
    } else {
        for d in snap.displays {
            print("  - 型号=\(d.productName), 序列号=\(d.serial)")
        }
    }
    print("物理网络网关 (\(snap.gateways.count)):")
    if snap.gateways.isEmpty {
        print("  (无)")
    } else {
        for g in snap.gateways {
            print("  - 接口=\(g.interface), 网关IP=\(g.routerIP), 网关MAC=\(g.routerMAC)")
        }
    }
    print("是否命中公司环境: \(snap.isInOffice ? "是 (80%)" : "否 (100%)")")
    if !snap.matchedSignals.isEmpty {
        print("命中指纹:")
        for s in snap.matchedSignals {
            print("  - \(s)")
        }
    }
}

func printStatus() {
    let config = loadOrInitConfig()
    let snap = EnvironmentDetector.capture(config: config)
    let sysLimit = readSystemChargeLimit()
    let effLimit = effectiveCurrentChargeLimit(isOnACPower: snap.isOnACPower)
    let daemon = isDaemonRunning()
    let ov = loadOverride()
    let state = loadDaemonState()

    print("=== ChargeLimitDaemon 状态 ===")
    print("守护进程: \(daemon.running ? "运行中 (PID=\(daemon.pid ?? 0))" : "未运行")")
    if snap.isOnACPower {
        print("系统当前真实上限: \(sysLimit.map { "\($0)%" } ?? "读取失败")（外接供电实测）")
    } else {
        print("系统当前真实上限: 电池供电待机（已向系统设定：\(effLimit.map { "\($0)%" } ?? "未知")）")
    }
    print("环境判定: \(snap.isInOffice ? "在公司（规则目标 80%）" : "非公司/外出（规则目标 100%）")")
    if !snap.matchedSignals.isEmpty {
        print("命中指纹: \(snap.matchedSignals.joined(separator: "; "))")
    }
    if let ov = ov, ov.enabled, ov.expiresAt > Date() {
        print("今日临时充满 100%: 已开启（过期时间：\(formatShortDateTime(ov.expiresAt))）")
    } else {
        print("今日临时充满 100%: 未开启")
    }
    if let state = state {
        print("最近同步状态: mode=\(state.mode), target=\(state.targetLimit)%, 更新于 \(formatShortDateTime(state.updatedAt))")
    }
}

struct BoostOperationResult {
    var ok: Bool
    var target: Int
    var actual: Int?
    var mode: String
    var expiresAt: Date?
    var isInOffice: Bool
    var errorMessage: String?
}

func performEnableBoost() -> BoostOperationResult {
    let config = loadOrInitConfig()
    let snap = EnvironmentDetector.capture(config: config)
    let now = Date()
    let expiresAt = computeNextBoostExpiry(expireHour: config.boostExpireHour, now: now)
    let ov = OverrideState(
        enabled: true,
        createdAt: now,
        expiresAt: expiresAt,
        reason: "用户手动开启今日临时充满 100%"
    )

    let lock = FileLock(path: AppPaths.lockFile.path)
    do {
        try saveOverride(ov)
    } catch {
        lock?.unlock()
        let errText = "写入 override.json 失败：\(error)"
        Logger.shared.log(errText, mirrorToStdout: true)
        return BoostOperationResult(
            ok: false,
            target: 100,
            actual: readSystemChargeLimit(),
            mode: "boost_100",
            expiresAt: expiresAt,
            isInOffice: snap.isInOffice,
            errorMessage: errText
        )
    }

    let ok = applyChargeLimitLocked(
        target: 100,
        mode: "boost_100",
        matchedSignals: snap.matchedSignals,
        reason: "用户开启今日临时充满 100%",
        config: config,
        sendUserNotice: false
    )
    let actual = readSystemChargeLimit()
    lock?.unlock()
    notifyRunningDaemon()

    if ok {
        let msg = "已开启今日临时充满 100%（有效期至 \(formatShortDateTime(expiresAt))，再点一次可取消）"
        Logger.shared.log(msg, mirrorToStdout: true)
    }
    return BoostOperationResult(
        ok: ok,
        target: 100,
        actual: actual,
        mode: "boost_100",
        expiresAt: expiresAt,
        isInOffice: snap.isInOffice,
        errorMessage: ok ? nil : "调用快捷指令或核对系统上限失败，请查看日志"
    )
}

func performCancelBoost() -> BoostOperationResult {
    let config = loadOrInitConfig()
    let snap = EnvironmentDetector.capture(config: config)

    let lock = FileLock(path: AppPaths.lockFile.path)
    removeOverrideIfExists()

    let target = snap.isInOffice ? 80 : 100
    let mode = snap.isInOffice ? "office_80" : "away_100"
    let ok = applyChargeLimitLocked(
        target: target,
        mode: mode,
        matchedSignals: snap.matchedSignals,
        reason: "用户取消今日临时充满，恢复自动策略",
        config: config,
        sendUserNotice: false
    )
    let actual = readSystemChargeLimit()
    lock?.unlock()
    notifyRunningDaemon()

    if ok {
        let msg = "已取消临时充满，恢复\(snap.isInOffice ? "公司 80%" : "外出 100%")"
        Logger.shared.log(msg, mirrorToStdout: true)
    }
    return BoostOperationResult(
        ok: ok,
        target: target,
        actual: actual,
        mode: mode,
        expiresAt: nil,
        isInOffice: snap.isInOffice,
        errorMessage: ok ? nil : "调用快捷指令或核对系统上限失败，请查看日志"
    )
}

func enableBoost() {
    let res = performEnableBoost()
    let actualText = res.actual.map { "\($0)%" } ?? "未知"
    if res.ok, let expiresAt = res.expiresAt {
        sendNotification(
            title: "充电上限已设为 100%",
            body: "系统实测 \(actualText)，有效期至 \(formatShortDateTime(expiresAt))",
            sound: "Glass",
            wait: true
        )
    } else {
        sendNotification(
            title: "充电上限切换未确认生效",
            body: "目标 100%，系统实测 \(actualText)",
            sound: "Basso",
            wait: true
        )
        exit(1)
    }
}

func cancelBoost() {
    let res = performCancelBoost()
    let actualText = res.actual.map { "\($0)%" } ?? "未知"
    if res.ok {
        sendNotification(
            title: "充电上限已恢复为 \(res.target)%",
            body: "系统实测 \(actualText)，已恢复\(res.isInOffice ? "公司 80%" : "外出 100%")自动策略",
            sound: "Glass",
            wait: true
        )
    } else {
        sendNotification(
            title: "充电上限恢复未确认生效",
            body: "目标 \(res.target)%，系统实测 \(actualText)",
            sound: "Basso",
            wait: true
        )
        exit(1)
    }
}

func toggleBoost() {
    if let ov = loadOverride(), ov.enabled, ov.expiresAt > Date() {
        cancelBoost()
    } else {
        enableBoost()
    }
}

// MARK: - 原生瞬时交互确认弹窗（--ui 模式）

enum BoostActionKind {
    case enable
    case cancel
    case toggle
}

struct InstantBoostSwitchInfo {
    var ok: Bool
    var wasEnable: Bool
    var target: Int
    var expiresAt: Date?
    var isInOffice: Bool
    var errorMessage: String?
}

func triggerAsyncRecheckFallbackIfNeeded() {
    if isDaemonRunning().running {
        notifyRunningDaemon()
        return
    }
    let binURL = AppPaths.supportDir.appendingPathComponent("ChargeLimitDaemon")
    let proc = Process()
    proc.executableURL = binURL
    proc.arguments = ["--recheck"]
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    try? proc.run()
}

func instantToggleBoostForUI(actionKind: BoostActionKind) -> InstantBoostSwitchInfo {
    let wasEnable: Bool
    switch actionKind {
    case .enable:
        wasEnable = true
    case .cancel:
        wasEnable = false
    case .toggle:
        if let ov = loadOverride(), ov.enabled, ov.expiresAt > Date() {
            wasEnable = false
        } else {
            wasEnable = true
        }
    }

    let config = loadOrInitConfig()
    let snap = EnvironmentDetector.capture(config: config)

    if wasEnable {
        let now = Date()
        let expiresAt = computeNextBoostExpiry(expireHour: config.boostExpireHour, now: now)
        let ov = OverrideState(
            enabled: true,
            createdAt: now,
            expiresAt: expiresAt,
            reason: "用户手动开启今日临时充满 100%"
        )
        do {
            try saveOverride(ov)
        } catch {
            let errText = "写入 override.json 失败：\(error)"
            Logger.shared.log(errText, mirrorToStdout: true)
            return InstantBoostSwitchInfo(
                ok: false,
                wasEnable: true,
                target: 100,
                expiresAt: expiresAt,
                isInOffice: snap.isInOffice,
                errorMessage: errText
            )
        }
        Logger.shared.log("已受理开启今日临时充满 100%（有效期至 \(formatShortDateTime(expiresAt))，后台异步同步中）", mirrorToStdout: true)
        triggerAsyncRecheckFallbackIfNeeded()
        return InstantBoostSwitchInfo(
            ok: true,
            wasEnable: true,
            target: 100,
            expiresAt: expiresAt,
            isInOffice: snap.isInOffice,
            errorMessage: nil
        )
    } else {
        removeOverrideIfExists()
        let target = snap.isInOffice ? 80 : 100
        Logger.shared.log("已受理取消临时充满，恢复\(snap.isInOffice ? "公司 80%" : "外出 100%")（后台异步同步中）", mirrorToStdout: true)
        triggerAsyncRecheckFallbackIfNeeded()
        return InstantBoostSwitchInfo(
            ok: true,
            wasEnable: false,
            target: target,
            expiresAt: nil,
            isInOffice: snap.isInOffice,
            errorMessage: nil
        )
    }
}

final class EscClosableWindow: NSWindow {
    var onEscape: (() -> Void)?

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }
}

final class BoostFeedbackWindowController: NSObject, NSWindowDelegate {
    private let actionKind: BoostActionKind
    private let autoCloseSeconds: TimeInterval?

    private var window: EscClosableWindow!
    private var exitCode: Int32 = 0
    private var autoCloseTimer: Timer?

    init(actionKind: BoostActionKind, autoCloseSeconds: TimeInterval?) {
        self.actionKind = actionKind
        self.autoCloseSeconds = autoCloseSeconds
        super.init()
    }

    func runModalLoop() -> Int32 {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let info = instantToggleBoostForUI(actionKind: actionKind)
        exitCode = info.ok ? 0 : 1

        buildWindow(info: info)
        window.center()
        app.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)

        if info.ok {
            NSSound(named: NSSound.Name("Glass"))?.play()
        } else {
            NSSound(named: NSSound.Name("Basso"))?.play()
        }

        if let delay = autoCloseSeconds, delay >= 0 {
            autoCloseTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
                self?.closeAndTerminate()
            }
        }

        app.run()
        return exitCode
    }

    private func loadBoostIconImage() -> NSImage? {
        let candidates = [
            URL(fileURLWithPath: "/Applications/临时充满100%.app/Contents/Resources/AppIcon.icns"),
            AppPaths.home.appendingPathComponent("Applications/临时充满100%.app/Contents/Resources/AppIcon.icns")
        ]
        for url in candidates {
            if let img = NSImage(contentsOf: url) {
                return img
            }
        }
        return NSImage(systemSymbolName: "battery.100percent.bolt", accessibilityDescription: "充电上限")
    }

    private func buildWindow(info: InstantBoostSwitchInfo) {
        let win = EscClosableWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 176),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "充电上限控制"
        win.isReleasedWhenClosed = false
        win.level = .floating
        win.delegate = self
        win.onEscape = { [weak self] in
            self?.closeAndTerminate()
        }
        self.window = win

        let content = NSView(frame: win.contentRect(forFrameRect: win.frame))
        content.translatesAutoresizingMaskIntoConstraints = false
        win.contentView = content

        let icon = NSImageView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.image = loadBoostIconImage()

        let titleText: String
        let detailText: String
        if !info.ok {
            titleText = "切换失败"
            detailText = info.errorMessage ?? "请检查日志 ~/Library/Logs/ChargeLimitDaemon.log"
        } else if info.wasEnable {
            let expiresText = info.expiresAt.map { formatShortDateTime($0) } ?? "次日 06:00"
            titleText = "已切换至 100%"
            detailText = """
            今日临时充满已开启（有效期至 \(expiresText)）。
            期间在公司不会自动拉回 80%，再次运行可随时取消。
            """
        } else if info.isInOffice {
            titleText = "已切换至 80%"
            detailText = "已关闭临时充满，恢复公司 80% 自动保护模式。"
        } else {
            titleText = "已切换至 100%"
            detailText = "已关闭临时充满，当前处于外出模式（自动保持 100%）。"
        }

        let title = NSTextField(labelWithString: titleText)
        title.translatesAutoresizingMaskIntoConstraints = false
        title.font = NSFont.boldSystemFont(ofSize: 17)
        title.lineBreakMode = .byWordWrapping
        title.maximumNumberOfLines = 2

        let detail = NSTextField(wrappingLabelWithString: detailText)
        detail.translatesAutoresizingMaskIntoConstraints = false
        detail.font = NSFont.systemFont(ofSize: 13)
        detail.textColor = .secondaryLabelColor
        detail.maximumNumberOfLines = 4

        let btn = NSButton(title: "好", target: self, action: #selector(handleOkClicked))
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.bezelStyle = .rounded
        btn.controlSize = .regular
        btn.keyEquivalent = "\r"
        btn.bezelColor = .controlAccentColor

        content.addSubview(icon)
        content.addSubview(title)
        content.addSubview(detail)
        content.addSubview(btn)

        NSLayoutConstraint.activate([
            content.widthAnchor.constraint(equalToConstant: 420),
            content.heightAnchor.constraint(greaterThanOrEqualToConstant: 172),

            icon.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 22),
            icon.topAnchor.constraint(equalTo: content.topAnchor, constant: 22),
            icon.widthAnchor.constraint(equalToConstant: 64),
            icon.heightAnchor.constraint(equalToConstant: 64),

            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 18),
            title.topAnchor.constraint(equalTo: content.topAnchor, constant: 24),
            title.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22),

            detail.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            detail.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 10),
            detail.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22),

            btn.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22),
            btn.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -18),
            btn.topAnchor.constraint(greaterThanOrEqualTo: detail.bottomAnchor, constant: 18),
            btn.widthAnchor.constraint(greaterThanOrEqualToConstant: 84)
        ])

        win.defaultButtonCell = btn.cell as? NSButtonCell
        win.makeFirstResponder(btn)
    }

    @objc private func handleOkClicked() {
        closeAndTerminate()
    }

    private func closeAndTerminate() {
        autoCloseTimer?.invalidate()
        autoCloseTimer = nil
        window.close()
        NSApplication.shared.stop(nil)
        let ev = NSEvent.otherEvent(
            with: .applicationDefined,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            subtype: 0,
            data1: 0,
            data2: 0
        )
        if let ev = ev {
            NSApplication.shared.postEvent(ev, atStart: true)
        }
    }

    func windowWillClose(_ notification: Notification) {
        autoCloseTimer?.invalidate()
        autoCloseTimer = nil
        NSApplication.shared.stop(nil)
        let ev = NSEvent.otherEvent(
            with: .applicationDefined,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            subtype: 0,
            data1: 0,
            data2: 0
        )
        if let ev = ev {
            NSApplication.shared.postEvent(ev, atStart: true)
        }
    }
}

func runBoostUI(actionKind: BoostActionKind, autoCloseSeconds: TimeInterval?) {
    let controller = BoostFeedbackWindowController(actionKind: actionKind, autoCloseSeconds: autoCloseSeconds)
    let code = controller.runModalLoop()
    exit(code)
}

func recheckNow() {
    let config = loadOrInitConfig()
    let snap = EnvironmentDetector.capture(config: config)
    var ov = loadOverride()
    if let curOv = ov, curOv.expiresAt <= Date() {
        removeOverrideIfExists()
        ov = nil
    }

    let target: Int
    let mode: String
    if let curOv = ov, curOv.enabled {
        target = 100
        mode = "boost_100"
    } else if snap.isInOffice {
        target = 80
        mode = "office_80"
    } else {
        target = 100
        mode = "away_100"
    }

    let ok = applyChargeLimit(
        target: target,
        mode: mode,
        matchedSignals: snap.matchedSignals,
        reason: "手动 --recheck",
        config: config,
        sendUserNotice: false
    )
    notifyRunningDaemon()
    print("已同步充电上限为 \(target)%（模式：\(mode)）")
    if !ok { exit(1) }
}

func printHelp() {
    print("""
    ChargeLimitDaemon - macOS 原生事件驱动充电上限管理守护进程

    用法:
      ChargeLimitDaemon [--daemon]       启动后台事件守护进程（默认）
      ChargeLimitDaemon --status         查看当前状态、系统真实上限与临时充满状态
      ChargeLimitDaemon --env            打印当前探测到的外接显示器与物理网关
      ChargeLimitDaemon --boost          开启「今日临时充满 100%」（默认至次日 06:00）
      ChargeLimitDaemon --cancel-boost   提前取消临时充满并恢复自动策略
      ChargeLimitDaemon --boost-toggle   切换「今日临时充满 100%」开关
      ChargeLimitDaemon --recheck        立即重新探测并同步一次充电上限
      ChargeLimitDaemon --help           显示此帮助

    可选参数（配合 --boost / --cancel-boost / --boost-toggle）:
      --ui                               弹出原生状态与结果确认窗口
      --auto-close <秒>                  确认窗口显示指定秒数后自动关闭（供自动化测试）
    """)
}

// MARK: - 程序入口

let rawArgs = Array(CommandLine.arguments.dropFirst())
var cmd: String? = nil
var useUI = false
var autoCloseSeconds: TimeInterval? = nil

var idx = 0
while idx < rawArgs.count {
    let arg = rawArgs[idx]
    switch arg {
    case "--ui":
        useUI = true
    case "--auto-close":
        guard idx + 1 < rawArgs.count, let val = Double(rawArgs[idx + 1]) else {
            fputs("--auto-close 需要提供有效的秒数\n", stderr)
            exit(2)
        }
        autoCloseSeconds = val
        idx += 1
    case "--daemon", "--env", "--status", "--boost", "--cancel-boost", "--boost-toggle", "--recheck", "--help", "-h":
        if cmd != nil {
            fputs("参数冲突：不能同时指定多个主命令（\(cmd!) 与 \(arg)）\n", stderr)
            exit(2)
        }
        cmd = arg
    default:
        fputs("未知参数：\(arg)\n", stderr)
        printHelp()
        exit(2)
    }
    idx += 1
}

let activeCmd = cmd ?? "--daemon"

switch activeCmd {
case "--daemon":
    let runner = DaemonRunner()
    runner.run()
case "--env":
    printEnv()
case "--status":
    printStatus()
case "--boost":
    if useUI {
        runBoostUI(actionKind: .enable, autoCloseSeconds: autoCloseSeconds)
    } else {
        enableBoost()
    }
case "--cancel-boost":
    if useUI {
        runBoostUI(actionKind: .cancel, autoCloseSeconds: autoCloseSeconds)
    } else {
        cancelBoost()
    }
case "--boost-toggle":
    if useUI {
        runBoostUI(actionKind: .toggle, autoCloseSeconds: autoCloseSeconds)
    } else {
        toggleBoost()
    }
case "--recheck":
    recheckNow()
case "--help", "-h":
    printHelp()
default:
    fputs("未知参数：\(activeCmd)\n", stderr)
    printHelp()
    exit(2)
}
