import Cocoa
import Foundation

// MARK: - 硬件传感器快照

struct FanReading: Identifiable, Equatable {
    let id: Int
    let name: String
    let currentRPM: Double
    let minRPM: Double
    let maxRPM: Double

    var loadRatio: Double {
        guard maxRPM > 0 else { return 0 }
        return min(max(currentRPM / maxRPM, 0), 1)
    }
}

struct SystemPowerSnapshot: Equatable {
    let systemWatts: Double
    let sourceLabel: String          // "SMC" 或 "Battery"
    let fans: [FanReading]
    let isOnACPower: Bool
    let batteryPercent: Int
    let isCharging: Bool
    let timestamp: Date

    var maxFanRPM: Double {
        fans.map(\.currentRPM).max() ?? 0
    }

    var anyFanSpinning: Bool {
        fans.contains { $0.currentRPM >= 100 }
    }

    static let empty = SystemPowerSnapshot(
        systemWatts: 0,
        sourceLabel: "--",
        fans: [],
        isOnACPower: false,
        batteryPercent: 0,
        isCharging: false,
        timestamp: Date()
    )
}

// MARK: - 应用进程树能耗快照

struct AppGroupMetrics: Identifiable {
    let id: String                   // 稳定分组键（bundleID 或主进程名）
    let displayName: String
    let bundleID: String?
    let executablePath: String?
    let rootPID: pid_t
    let pids: [pid_t]
    let watts: Double                // 进程树合并内核实测纯 CPU 核耗（W，用于精准告警判断）
    var estimatedSystemWatts: Double = 0 // 按整机 SMC 动态功耗加权归因估算瓦数（W，用于排行直观展示）
    let cpuPercent: Double           // 进程树合并 CPU%
    let gpuPercent: Double           // 进程树合并 GPU 占比（估算 %）
    let idleWakeupsPerSec: Double    // 每秒芯片深度休眠唤醒次数
    let intrWakeupsPerSec: Double    // 每秒中断唤醒次数
    let diskMBPerSec: Double         // 每秒磁盘读写 MB/s
    let isPreventingSleep: Bool      // 是否持有防休眠锁
    let assertionNames: [String]
    var isSystemAudioActive: Bool = false // 系统当前是否有真实音频输出/输入流在运行
    let isFrontmost: Bool
    let hasVisibleWindow: Bool
    let isWhitelisted: Bool
    let isSystemProtected: Bool
    let iconPath: String?
    var icon: NSImage?

    var processCount: Int { pids.count }

    /// 是否属于后台运行（非前台激活）
    var isBackground: Bool { !isFrontmost }

    /// 是否纯后台无可见窗口
    var isHeadlessBackground: Bool { !isFrontmost && !hasVisibleWindow }
}

// MARK: - 异常告警定义

enum AnomalyKind: String, Codable, Hashable {
    case highPower = "持续高功耗"
    case stealthGPU = "后台持续 GPU 渲染"
    case wakeupStorm = "高频芯片唤醒风暴"
    case sleepBlocker = "后台阻止系统休眠"
    case phantomAudioSleepBlocker = "无声赖占防休眠锁"
}

struct AnomalyAlert: Identifiable {
    let id = UUID()
    let createdAt: Date
    let app: AppGroupMetrics
    let reasons: [AnomalyKind]
    let sustainedSeconds: TimeInterval
    let detailSummary: String
    let isSimulated: Bool
    var resolution: String?          // "已停止" / "已忽略 1 小时" / "已加入白名单" / "已关闭"
}

// MARK: - 用户配置与默认白名单

final class MonitorSettings: ObservableObject {
    static let shared = MonitorSettings()

    private let defaults = UserDefaults.standard

    /// 默认正常高能耗白名单（视频渲染、转码、编译、IDE、虚拟机、核心工具）
    static let defaultWhitelist: [String] = [
        "Final Cut Pro",
        "Compressor",
        "Motion",
        "DaVinci Resolve",
        "Adobe Premiere Pro",
        "Adobe After Effects",
        "Adobe Media Encoder",
        "剪映专业版",
        "CapCut",
        "HandBrake",
        "ffmpeg",
        "OBS",
        "Screen Studio",
        "Xcode",
        "swift-frontend",
        "clang",
        "rustc",
        "cargo",
        "Docker",
        "OrbStack",
        "Parallels Desktop",
        "VMware Fusion",
        "Blender",
        "Antigravity",
        "PowerGuard",
        "Time Machine",
        "backupd"
    ]

    @Published var isMonitoringEnabled: Bool {
        didSet { defaults.set(isMonitoringEnabled, forKey: "pg.monitoringEnabled") }
    }

    /// 轨道 A：后台应用持续功耗阈值（瓦特 W）
    @Published var powerThresholdWatts: Double {
        didSet { defaults.set(powerThresholdWatts, forKey: "pg.powerThresholdWatts") }
    }

    /// 轨道 A：持续高功耗触发时长（分钟）
    @Published var powerDurationMinutes: Double {
        didSet { defaults.set(powerDurationMinutes, forKey: "pg.powerDurationMinutes") }
    }

    /// 轨道 B：是否开启隐性偷电检测（GPU / 唤醒风暴 / 防休眠）
    @Published var enableStealthDetection: Bool {
        didSet { defaults.set(enableStealthDetection, forKey: "pg.enableStealthDetection") }
    }

    /// 轨道 B：隐性偷电持续触发时长（分钟）
    @Published var stealthDurationMinutes: Double {
        didSet { defaults.set(stealthDurationMinutes, forKey: "pg.stealthDurationMinutes") }
    }

    /// 轨道 B：后台 GPU 异常占比阈值（%）
    @Published var gpuThresholdPercent: Double {
        didSet { defaults.set(gpuThresholdPercent, forKey: "pg.gpuThresholdPercent") }
    }

    /// 轨道 B：芯片休眠唤醒风暴阈值（次/秒）
    @Published var wakeupsThresholdPerSec: Double {
        didSet { defaults.set(wakeupsThresholdPerSec, forKey: "pg.wakeupsThresholdPerSec") }
    }

    /// 轨道 B：是否监控后台异常防休眠锁
    @Published var enableSleepBlockerDetection: Bool {
        didSet { defaults.set(enableSleepBlockerDetection, forKey: "pg.enableSleepBlockerDetection") }
    }

    /// 菜单栏展示：显示整机实时瓦数
    @Published var menuBarShowWatts: Bool {
        didSet { defaults.set(menuBarShowWatts, forKey: "pg.menuBarShowWatts") }
    }

    /// 菜单栏展示：显示风扇转速
    @Published var menuBarShowFans: Bool {
        didSet { defaults.set(menuBarShowFans, forKey: "pg.menuBarShowFans") }
    }

    /// 菜单栏展示：风扇 0 转时隐藏转速数字（更省菜单栏空间）
    @Published var menuBarHideIdleFans: Bool {
        didSet { defaults.set(menuBarHideIdleFans, forKey: "pg.menuBarHideIdleFans") }
    }

    /// 历史耗电排行优先大字显示平均功率（W），false 则优先显示累计电量（mWh / Wh）
    @Published var rankShowAvgWattsPrimary: Bool {
        didSet { defaults.set(rankShowAvgWattsPrimary, forKey: "pg.rankShowAvgWattsPrimary") }
    }

    /// 白名单条目（匹配应用名、Bundle ID 或进程名，大小写不敏感）
    @Published var whitelist: [String] {
        didSet { defaults.set(whitelist, forKey: "pg.whitelist") }
    }

    private init() {
        self.isMonitoringEnabled = defaults.object(forKey: "pg.monitoringEnabled") as? Bool ?? true
        self.powerThresholdWatts = defaults.object(forKey: "pg.powerThresholdWatts") as? Double ?? 3.0
        self.powerDurationMinutes = defaults.object(forKey: "pg.powerDurationMinutes") as? Double ?? 3.0
        self.enableStealthDetection = defaults.object(forKey: "pg.enableStealthDetection") as? Bool ?? true
        self.stealthDurationMinutes = defaults.object(forKey: "pg.stealthDurationMinutes") as? Double ?? 5.0
        self.gpuThresholdPercent = defaults.object(forKey: "pg.gpuThresholdPercent") as? Double ?? 15.0
        self.wakeupsThresholdPerSec = defaults.object(forKey: "pg.wakeupsThresholdPerSec") as? Double ?? 150.0
        self.enableSleepBlockerDetection = defaults.object(forKey: "pg.enableSleepBlockerDetection") as? Bool ?? true
        self.menuBarShowWatts = defaults.object(forKey: "pg.menuBarShowWatts") as? Bool ?? true
        self.menuBarShowFans = defaults.object(forKey: "pg.menuBarShowFans") as? Bool ?? true
        self.menuBarHideIdleFans = defaults.object(forKey: "pg.menuBarHideIdleFans") as? Bool ?? false
        self.rankShowAvgWattsPrimary = defaults.object(forKey: "pg.rankShowAvgWattsPrimary") as? Bool ?? true
        self.whitelist = defaults.stringArray(forKey: "pg.whitelist") ?? Self.defaultWhitelist
    }

    func isWhitelisted(displayName: String, bundleID: String?, executablePath: String?) -> Bool {
        let lowerName = displayName.lowercased()
        let lowerBundle = bundleID?.lowercased() ?? ""
        let lowerExec = (executablePath as NSString?)?.lastPathComponent.lowercased() ?? ""

        for entry in whitelist {
            let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if trimmed.isEmpty { continue }
            if lowerName == trimmed || lowerName.contains(trimmed) { return true }
            if !lowerBundle.isEmpty && (lowerBundle == trimmed || lowerBundle.contains(trimmed)) { return true }
            if !lowerExec.isEmpty && (lowerExec == trimmed || lowerExec.contains(trimmed)) { return true }
        }
        return false
    }

    func addWhitelist(_ entry: String) {
        let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !whitelist.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            whitelist.append(trimmed)
        }
    }

    func removeWhitelist(_ entry: String) {
        whitelist.removeAll { $0.caseInsensitiveCompare(entry) == .orderedSame }
    }

    func resetWhitelist() {
        whitelist = Self.defaultWhitelist
    }
}

// MARK: - 开机自启（LaunchAgent）

enum LaunchAtLoginManager {
    private static let label = "com.local.PowerGuard"

    private static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    static var isEnabled: Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    @discardableResult
    static func setEnabled(_ enabled: Bool) -> Bool {
        if !enabled {
            try? FileManager.default.removeItem(at: plistURL)
            return true
        }

        // 优先指向 ~/Applications 或 /Applications 下的 PowerGuard.app，若均不在则指向当前可执行文件
        let userAppBinary = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications/PowerGuard.app/Contents/MacOS/PowerGuard").path
        let systemAppBinary = "/Applications/PowerGuard.app/Contents/MacOS/PowerGuard"
        let execPath: String
        if FileManager.default.isExecutableFile(atPath: userAppBinary) {
            execPath = userAppBinary
        } else if FileManager.default.isExecutableFile(atPath: systemAppBinary) {
            execPath = systemAppBinary
        } else {
            execPath = Bundle.main.executablePath ?? ProcessInfo.processInfo.arguments[0]
        }

        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": [execPath],
            "RunAtLoad": true,
            "KeepAlive": false,
            "ProcessType": "Interactive"
        ]

        do {
            try FileManager.default.createDirectory(
                at: plistURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: plistURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}
