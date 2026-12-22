import Cocoa
import CoreAudio
import CoreGraphics
import Darwin
import Foundation
import IOKit
import IOKit.pwr_mgt

/// 主线程预先抓取的运行中 GUI 应用轻量值类型快照（避免后台线程触碰 NSWorkspace）
struct RunningAppBrief {
    let pid: pid_t
    let bundleID: String?
    let localizedName: String?
    let bundlePath: String?
    let executablePath: String?
    let isActive: Bool
}

/// 免 sudo 采集全系统用户进程的真实瓦数（ri_energy_nj）、CPU、GPU（IOAccelerator AppUsage）、
/// 唤醒次数、磁盘 I/O、防休眠断言与可见窗口状态，并按应用/进程树归并汇总。
final class ProcessSampler {
    private struct PrevRusage {
        let energyNJ: UInt64
        let cpuTicks: UInt64
        let idleWakeups: UInt64
        let intrWakeups: UInt64
        let diskBytes: UInt64
    }

    private struct RawProcessInfo {
        let pid: pid_t
        let ppid: pid_t
        let uid: uid_t
        let name: String
        let path: String
        let watts: Double
        let cpuPercent: Double
        let gpuPercent: Double
        let idleWakeupsPerSec: Double
        let intrWakeupsPerSec: Double
        let diskMBPerSec: Double
        let assertions: [String]
    }

    private var prevRusage: [pid_t: PrevRusage] = [:]
    private var prevGPUTimeNS: [pid_t: UInt64] = [:]
    private var prevSampleDate: Date?

    // 轻量缓存：避免每轮采样重复走磁盘读 Bundle 与进程路径（纯数据，不涉及 AppKit）
    private var pathCache: [pid_t: (startSec: UInt64, path: String)] = [:]
    private var outerAppCache: [String: OuterAppInfo] = [:]

    private let tbFactor: Double
    private let currentUID: uid_t = getuid()
    private let selfPID: pid_t = getpid()

    /// 绝不误杀的核心系统与桌面进程名
    private static let protectedNames: Set<String> = [
        "kernel_task", "launchd", "WindowServer", "loginwindow",
        "Finder", "Dock", "SystemUIServer", "ControlCenter",
        "NotificationCenter", "coreaudiod", "bluetoothd", "powerd",
        "mds", "mds_stores", "Spotlight", "cfprefsd", "distnoted",
        "UserEventAgent", "trustd", "securityd", "opendirectoryd",
        "caffeinate", "PowerGuard", "stats"
    ]

    /// 进程树归并时遇到这些 shell/宿主要停止向上爬升，避免把后台服务归到终端里
    private static let shellBoundaries: Set<String> = [
        "zsh", "bash", "sh", "fish", "tcsh", "csh", "dash", "login",
        "tmux", "screen", "sshd", "launchd", "Terminal", "iTerm2", "Warp", "Ghostty", "Alacritty"
    ]

    init() {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        self.tbFactor = tb.denom > 0 ? Double(tb.numer) / Double(tb.denom) : 1.0
    }

    // MARK: - 公开采样入口

    func sample(
        settings: MonitorSettings,
        runningApps: [RunningAppBrief]
    ) -> [AppGroupMetrics] {
        let now = Date()
        let dt = prevSampleDate.map { now.timeIntervalSince($0) } ?? 0
        let hasValidDelta = dt >= 0.5 && dt <= 60.0

        // 1. 整理主线程传入的 GUI 应用映射与前台 PID（纯值类型，100% 线程安全）
        var runningAppByPID: [pid_t: RunningAppBrief] = [:]
        var frontmostPID: pid_t = -1
        for app in runningApps {
            runningAppByPID[app.pid] = app
            if app.isActive {
                frontmostPID = app.pid
            }
        }

        // 2. 收集屏幕可见主窗口所属 PID（不需屏幕录制权限）
        let visibleWindowPIDs = fetchVisibleWindowPIDs()

        // 3. 收集免 sudo 的单进程 GPU 累计时间
        let currentGPUTime = fetchPerProcessGPUTimeNS()

        // 4. 收集防休眠断言（IOPMCopyAssertionsByProcess）及系统真实音频活动状态
        let (sleepAssertions, coreAudioHasAssertion) = fetchSleepAssertions()
        let systemAudioActive = coreAudioHasAssertion || (!sleepAssertions.isEmpty && isAnyCoreAudioDeviceRunning())

        // 5. 枚举系统所有 PID 并读取 proc_pid_rusage
        var pidBuffer = [pid_t](repeating: 0, count: 4096)
        let bytesCount = proc_listallpids(&pidBuffer, Int32(pidBuffer.count * MemoryLayout<pid_t>.size))
        let pidCount = max(0, Int(bytesCount) / MemoryLayout<pid_t>.size)

        var newRusage: [pid_t: PrevRusage] = [:]
        var aliveUserPIDs = Set<pid_t>()
        var rawProcesses: [pid_t: RawProcessInfo] = [:]
        var ppidMap: [pid_t: pid_t] = [:]
        var nameMap: [pid_t: String] = [:]
        var pathMap: [pid_t: String] = [:]

        for i in 0..<pidCount {
            let pid = pidBuffer[i]
            if pid <= 1 { continue }

            var bsdInfo = proc_bsdinfo()
            let bsdSize = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, Int32(MemoryLayout<proc_bsdinfo>.size))
            guard bsdSize == MemoryLayout<proc_bsdinfo>.size else { continue }

            let ppid = pid_t(bsdInfo.pbi_ppid)
            let uid = bsdInfo.pbi_uid
            ppidMap[pid] = ppid

            // 仅深入采样当前用户进程（跳过 root 等系统进程，既省开销又防误杀）
            if uid != currentUID { continue }
            aliveUserPIDs.insert(pid)

            let startSec = bsdInfo.pbi_start_tvsec
            let path: String
            if let cached = pathCache[pid], cached.startSec == startSec {
                path = cached.path
            } else {
                let fetched = fetchProcessPath(pid)
                pathCache[pid] = (startSec, fetched)
                path = fetched
            }
            let name = fetchProcessName(pid, bsdInfo: bsdInfo, path: path)
            nameMap[pid] = name
            pathMap[pid] = path

            var ri = rusage_info_v6()
            let rRet = withUnsafeMutablePointer(to: &ri) { ptr in
                proc_pid_rusage(
                    pid,
                    RUSAGE_INFO_V6,
                    UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: rusage_info_t?.self)
                )
            }
            guard rRet == 0 else { continue }

            let curSnap = PrevRusage(
                energyNJ: ri.ri_energy_nj,
                cpuTicks: ri.ri_user_time &+ ri.ri_system_time,
                idleWakeups: ri.ri_pkg_idle_wkups,
                intrWakeups: ri.ri_interrupt_wkups,
                diskBytes: ri.ri_diskio_bytesread &+ ri.ri_diskio_byteswritten
            )
            newRusage[pid] = curSnap

            var watts = 0.0
            var cpuPct = 0.0
            var gpuPct = 0.0
            var idleWPerSec = 0.0
            var intrWPerSec = 0.0
            var diskMBPerSec = 0.0

            if hasValidDelta, let prev = prevRusage[pid] {
                if curSnap.energyNJ >= prev.energyNJ {
                    watts = Double(curSnap.energyNJ - prev.energyNJ) / 1e9 / dt
                }
                if curSnap.cpuTicks >= prev.cpuTicks {
                    let cpuSec = Double(curSnap.cpuTicks - prev.cpuTicks) * tbFactor / 1e9
                    cpuPct = (cpuSec / dt) * 100.0
                }
                if curSnap.idleWakeups >= prev.idleWakeups {
                    idleWPerSec = Double(curSnap.idleWakeups - prev.idleWakeups) / dt
                }
                if curSnap.intrWakeups >= prev.intrWakeups {
                    intrWPerSec = Double(curSnap.intrWakeups - prev.intrWakeups) / dt
                }
                if curSnap.diskBytes >= prev.diskBytes {
                    diskMBPerSec = Double(curSnap.diskBytes - prev.diskBytes) / 1_048_576.0 / dt
                }
            }

            if hasValidDelta,
               let curGPU = currentGPUTime[pid],
               let oldGPU = prevGPUTimeNS[pid],
               curGPU >= oldGPU {
                gpuPct = min(100.0, (Double(curGPU - oldGPU) / 1e9 / dt) * 100.0)
            }

            rawProcesses[pid] = RawProcessInfo(
                pid: pid,
                ppid: ppid,
                uid: uid,
                name: name,
                path: path,
                watts: watts,
                cpuPercent: cpuPct,
                gpuPercent: gpuPct,
                idleWakeupsPerSec: idleWPerSec,
                intrWakeupsPerSec: intrWPerSec,
                diskMBPerSec: diskMBPerSec,
                assertions: sleepAssertions[pid] ?? []
            )
        }

        prevRusage = newRusage
        prevGPUTimeNS = currentGPUTime
        prevSampleDate = now
        if pathCache.count > aliveUserPIDs.count + 64 {
            pathCache = pathCache.filter { aliveUserPIDs.contains($0.key) }
        }

        guard hasValidDelta else { return [] }

        // 6. 按应用 / 进程树归并汇总
        struct GroupBucket {
            let key: String
            var displayName: String
            var bundleID: String?
            var executablePath: String?
            var rootPID: pid_t
            var pids: [pid_t] = []
            var watts: Double = 0
            var cpuPercent: Double = 0
            var gpuPercent: Double = 0
            var idleWakeupsPerSec: Double = 0
            var intrWakeupsPerSec: Double = 0
            var diskMBPerSec: Double = 0
            var assertions: Set<String> = []
            var isFrontmost: Bool = false
            var hasVisibleWindow: Bool = false
            var isSystemProtected: Bool = false
            var iconPath: String? = nil
        }

        var buckets: [String: GroupBucket] = [:]

        for (pid, proc) in rawProcesses {
            let resolved = resolveGroupIdentity(
                pid: pid,
                rawProcesses: rawProcesses,
                ppidMap: ppidMap,
                nameMap: nameMap,
                pathMap: pathMap,
                runningAppByPID: runningAppByPID
            )

            var bucket = buckets[resolved.key] ?? GroupBucket(
                key: resolved.key,
                displayName: resolved.displayName,
                bundleID: resolved.bundleID,
                executablePath: resolved.executablePath,
                rootPID: resolved.rootPID,
                iconPath: resolved.iconPath
            )

            bucket.pids.append(pid)
            bucket.watts += proc.watts
            bucket.cpuPercent += proc.cpuPercent
            bucket.gpuPercent = min(100.0, bucket.gpuPercent + proc.gpuPercent)
            bucket.idleWakeupsPerSec += proc.idleWakeupsPerSec
            bucket.intrWakeupsPerSec += proc.intrWakeupsPerSec
            bucket.diskMBPerSec += proc.diskMBPerSec
            for a in proc.assertions { bucket.assertions.insert(a) }
            if pid == frontmostPID || resolved.rootPID == frontmostPID {
                bucket.isFrontmost = true
            }
            if visibleWindowPIDs.contains(pid) || visibleWindowPIDs.contains(resolved.rootPID) {
                bucket.hasVisibleWindow = true
            }
            if isProtected(pid: pid, name: proc.name, path: proc.path, bundleID: resolved.bundleID) {
                bucket.isSystemProtected = true
            }
            if bucket.iconPath == nil, let icp = resolved.iconPath {
                bucket.iconPath = icp
            }

            buckets[resolved.key] = bucket
        }

        // 7. 转换为 AppGroupMetrics 并按能耗综合排序（icon 留给主线程按缓存补齐）
        let groups: [AppGroupMetrics] = buckets.values.map { b in
            let whitelisted = settings.isWhitelisted(
                displayName: b.displayName,
                bundleID: b.bundleID,
                executablePath: b.executablePath
            )
            return AppGroupMetrics(
                id: b.key,
                displayName: b.displayName,
                bundleID: b.bundleID,
                executablePath: b.executablePath,
                rootPID: b.rootPID,
                pids: b.pids.sorted(),
                watts: b.watts,
                estimatedSystemWatts: b.watts,
                cpuPercent: b.cpuPercent,
                gpuPercent: b.gpuPercent,
                idleWakeupsPerSec: b.idleWakeupsPerSec,
                intrWakeupsPerSec: b.intrWakeupsPerSec,
                diskMBPerSec: b.diskMBPerSec,
                isPreventingSleep: !b.assertions.isEmpty,
                assertionNames: Array(b.assertions).sorted(),
                isSystemAudioActive: systemAudioActive,
                isFrontmost: b.isFrontmost,
                hasVisibleWindow: b.hasVisibleWindow,
                isWhitelisted: whitelisted,
                isSystemProtected: b.isSystemProtected,
                iconPath: b.iconPath,
                icon: nil
            )
        }

        return groups.sorted { lhs, rhs in
            if abs(lhs.watts - rhs.watts) > 0.02 {
                return lhs.watts > rhs.watts
            }
            return lhs.cpuPercent > rhs.cpuPercent
        }
    }

    // MARK: - 归并应用身份解析

    private struct ResolvedGroup {
        let key: String
        let displayName: String
        let bundleID: String?
        let executablePath: String?
        let rootPID: pid_t
        let iconPath: String?
    }

    private func resolveGroupIdentity(
        pid: pid_t,
        rawProcesses: [pid_t: RawProcessInfo],
        ppidMap: [pid_t: pid_t],
        nameMap: [pid_t: String],
        pathMap: [pid_t: String],
        runningAppByPID: [pid_t: RunningAppBrief]
    ) -> ResolvedGroup {
        // 沿父进程链向上寻找所属的最外层 App（停在 launchd 或终端 shell）
        var chain: [pid_t] = []
        var cur = pid
        var visited = Set<pid_t>()

        while cur > 1 && !visited.contains(cur) && chain.count < 12 {
            visited.insert(cur)
            let curName = nameMap[cur] ?? ""
            if cur != pid && Self.shellBoundaries.contains(curName) {
                break
            }
            chain.append(cur)
            guard let parent = ppidMap[cur], parent > 1 else { break }
            // 如果父进程不属于当前用户（不在 rawProcesses 且不在 runningAppByPID），停止爬升
            if rawProcesses[parent] == nil && runningAppByPID[parent] == nil {
                break
            }
            cur = parent
        }

        // 优先从最外层祖先向下找带完整 Bundle 的 GUI App（如 Google Chrome、OpenClaw、WeChat）
        for candidate in chain.reversed() {
            if let app = runningAppByPID[candidate],
               let bid = app.bundleID,
               !bid.isEmpty {
                let candidateExecPath = pathMap[candidate] ?? app.executablePath ?? ""
                // 若是 Helper / WebContent 类子 App，看看路径上是否嵌套在主 .app 内部
                if let mainApp = extractOuterAppBundle(from: candidateExecPath) {
                    return ResolvedGroup(
                        key: "app:\(mainApp.bundlePath)",
                        displayName: mainApp.displayName,
                        bundleID: mainApp.bundleID ?? bid,
                        executablePath: candidateExecPath,
                        rootPID: candidate,
                        iconPath: mainApp.bundlePath
                    )
                }
                let title = app.localizedName ?? nameMap[candidate] ?? bid
                return ResolvedGroup(
                    key: "bid:\(bid)",
                    displayName: title,
                    bundleID: bid,
                    executablePath: app.executablePath ?? pathMap[candidate],
                    rootPID: candidate,
                    iconPath: app.bundlePath ?? app.executablePath
                )
            }
        }

        // 次优：检查路径是否位于某个 .app 包内部（如 OpenClaw 内嵌的 bun / helper / XPC）
        for candidate in chain.reversed() {
            if let p = pathMap[candidate], let outer = extractOuterAppBundle(from: p) {
                return ResolvedGroup(
                    key: "app:\(outer.bundlePath)",
                    displayName: outer.displayName,
                    bundleID: outer.bundleID,
                    executablePath: p,
                    rootPID: candidate,
                    iconPath: outer.bundlePath
                )
            }
        }

        // 兜底：独立命令行 / 守护进程（如 bun / node / python / openclaw CLI）按最顶层非 shell 进程分组
        let rootPID = chain.last ?? pid
        let rootName = nameMap[rootPID] ?? nameMap[pid] ?? "PID \(pid)"
        let rootPath = pathMap[rootPID] ?? pathMap[pid] ?? ""

        // 对 ~/.openclaw/ 下的运行时进程自动归名识别为 OpenClaw
        if rootPath.lowercased().contains("/.openclaw/") || rootName.lowercased().contains("openclaw") {
            let iconPath = "/Applications/OpenClaw.app"
            return ResolvedGroup(
                key: "custom:openclaw",
                displayName: "OpenClaw",
                bundleID: "ai.openclaw.mac",
                executablePath: rootPath,
                rootPID: rootPID,
                iconPath: FileManager.default.fileExists(atPath: iconPath) ? iconPath : nil
            )
        }

        return ResolvedGroup(
            key: "proc:\(rootName.lowercased())",
            displayName: rootName,
            bundleID: nil,
            executablePath: rootPath,
            rootPID: rootPID,
            iconPath: nil
        )
    }

    private struct OuterAppInfo {
        let bundlePath: String
        let displayName: String
        let bundleID: String?
    }

    private func extractOuterAppBundle(from path: String) -> OuterAppInfo? {
        guard let range = path.range(of: ".app/") else { return nil }
        let bundlePath = String(path[..<range.lowerBound]) + ".app"
        if let cached = outerAppCache[bundlePath] {
            return cached
        }
        let displayName = ((bundlePath as NSString).lastPathComponent as NSString).deletingPathExtension
        let bundleID = Bundle(path: bundlePath)?.bundleIdentifier
        let info = OuterAppInfo(bundlePath: bundlePath, displayName: displayName, bundleID: bundleID)
        outerAppCache[bundlePath] = info
        return info
    }

    private func isProtected(pid: pid_t, name: String, path: String, bundleID: String?) -> Bool {
        if pid == selfPID { return true }
        if Self.protectedNames.contains(name) { return true }
        if path.hasPrefix("/System/") || path.hasPrefix("/usr/libexec/") || path.hasPrefix("/usr/sbin/") {
            return true
        }
        if let bid = bundleID, bid.hasPrefix("com.apple.") {
            // 仅保护系统核心服务；Safari/Final Cut 等苹果应用可监控但系统底层服务绝对保护
            let nonCoreAppleApps: Set<String> = [
                "com.apple.Safari", "com.apple.mail", "com.apple.Music",
                "com.apple.Photos", "com.apple.Preview", "com.apple.TV",
                "com.apple.Notes", "com.apple.FinalCut", "com.apple.dt.Xcode"
            ]
            if !nonCoreAppleApps.contains(bid) {
                return true
            }
        }
        return false
    }

    // MARK: - 底层系统信息采集助手

    private func fetchProcessPath(_ pid: pid_t) -> String {
        var buf = [CChar](repeating: 0, count: 4096)
        let len = proc_pidpath(pid, &buf, UInt32(buf.count))
        if len > 0 {
            return String(cString: buf)
        }
        return ""
    }

    private func fetchProcessName(_ pid: pid_t, bsdInfo: proc_bsdinfo, path: String) -> String {
        if !path.isEmpty {
            let last = (path as NSString).lastPathComponent
            if !last.isEmpty { return last }
        }
        var nameBuf = [CChar](repeating: 0, count: 256)
        if proc_name(pid, &nameBuf, 256) > 0 {
            let s = String(cString: nameBuf)
            if !s.isEmpty { return s }
        }
        var comm = bsdInfo.pbi_comm
        return withUnsafePointer(to: &comm) {
            $0.withMemoryRebound(to: CChar.self, capacity: 16) { String(cString: $0) }
        }
    }

    private func fetchVisibleWindowPIDs() -> Set<pid_t> {
        var result = Set<pid_t>()
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return result
        }
        for win in list {
            let layer = win[kCGWindowLayer as String] as? Int ?? 1
            if layer != 0 { continue }
            let alpha = win[kCGWindowAlpha as String] as? Double ?? 1.0
            if alpha < 0.05 { continue }
            if let bounds = win[kCGWindowBounds as String] as? [String: Any] {
                let w = bounds["Width"] as? Double ?? 0
                let h = bounds["Height"] as? Double ?? 0
                if w < 120 || h < 80 { continue }
            }
            if let ownerPID = win[kCGWindowOwnerPID as String] as? Int32 {
                result.insert(ownerPID)
            }
        }
        return result
    }

    /// 免 sudo 读取 Apple Silicon GPU 每个进程的累计 GPU 使用时间（纳秒）
    private func fetchPerProcessGPUTimeNS() -> [pid_t: UInt64] {
        var gpuByPID: [pid_t: UInt64] = [:]
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iter) == KERN_SUCCESS else {
            return gpuByPID
        }
        defer { IOObjectRelease(iter) }

        var svc = IOIteratorNext(iter)
        while svc != 0 {
            var childIter: io_iterator_t = 0
            if IORegistryEntryGetChildIterator(svc, kIOServicePlane, &childIter) == KERN_SUCCESS {
                var child = IOIteratorNext(childIter)
                while child != 0 {
                    var propsRef: Unmanaged<CFMutableDictionary>?
                    if IORegistryEntryCreateCFProperties(child, &propsRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                       let dict = propsRef?.takeRetainedValue() as? [String: Any],
                       let creator = dict["IOUserClientCreator"] as? String,
                       let pid = parsePIDFromCreator(creator),
                       let appUsage = dict["AppUsage"] as? [[String: Any]] {
                        var sumNS: UInt64 = 0
                        for item in appUsage {
                            if let ns = item["accumulatedGPUTime"] as? NSNumber {
                                sumNS &+= ns.uint64Value
                            }
                        }
                        if sumNS > 0 {
                            gpuByPID[pid, default: 0] &+= sumNS
                        }
                    }
                    IOObjectRelease(child)
                    child = IOIteratorNext(childIter)
                }
                IOObjectRelease(childIter)
            }
            IOObjectRelease(svc)
            svc = IOIteratorNext(iter)
        }
        return gpuByPID
    }

    private func parsePIDFromCreator(_ creator: String) -> pid_t? {
        // 格式通常为 "pid 1234, AppName"
        guard creator.hasPrefix("pid ") else { return nil }
        let after = creator.dropFirst(4)
        let numStr = after.prefix { $0.isNumber }
        return pid_t(numStr)
    }

    /// 免 sudo 读取当前所有进程持有的防休眠锁，同时检查 coreaudiod 是否正在活跃持锁
    private func fetchSleepAssertions() -> (assertionsByPID: [pid_t: [String]], coreAudioHasAssertion: Bool) {
        var result: [pid_t: [String]] = [:]
        var coreAudioActive = false
        var cfDict: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&cfDict) == kIOReturnSuccess,
              let dict = cfDict?.takeRetainedValue() as? [AnyHashable: Any] else {
            return (result, false)
        }

        let targetTypes: Set<String> = [
            "PreventUserIdleSystemSleep",
            "NoIdleSleepAssertion",
            "PreventSystemSleep",
            "PreventUserIdleDisplaySleep"
        ]

        for (key, value) in dict {
            let pid: pid_t
            if let num = key as? NSNumber {
                pid = num.int32Value
            } else if let str = key as? String, let parsed = pid_t(str) {
                pid = parsed
            } else {
                continue
            }

            guard let assertions = value as? [[String: Any]] else { continue }
            var matched: [String] = []
            for a in assertions {
                let type = a["AssertType"] as? String ?? ""
                if targetTypes.contains(type) {
                    let procName = (a["Process Name"] as? String ?? "").lowercased()
                    if procName == "coreaudiod" {
                        coreAudioActive = true
                    }
                    let name = a["AssertName"] as? String ?? type
                    matched.append(name)
                }
            }
            if !matched.isEmpty {
                result[pid] = matched
            }
        }
        return (result, coreAudioActive)
    }

    /// 极轻量查询 CoreAudio 硬件层：是否有任意音频输出/输入设备正在运行音频流
    /// 即使系统音量调到 0 静音播视频，只要音频流活跃仍会返回 true，杜绝误报
    private func isAnyCoreAudioDeviceRunning() -> Bool {
        var propSize: UInt32 = 0
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &propSize) == noErr,
              propSize > 0 else {
            return false
        }

        let count = Int(propSize) / MemoryLayout<AudioDeviceID>.size
        var devices = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &propSize, &devices) == noErr else {
            return false
        }

        var runAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        for dev in devices {
            var isRunning: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(dev, &runAddr, 0, nil, &size, &isRunning) == noErr, isRunning != 0 {
                return true
            }
        }
        return false
    }
}
