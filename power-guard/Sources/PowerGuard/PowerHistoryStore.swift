import Cocoa
import CoreGraphics
import Foundation

enum BatterySessionKind: String, Codable {
    case sleep
    case active
}

struct BatterySessionRecord: Codable, Identifiable, Equatable {
    let id: String
    let kind: BatterySessionKind
    let startTS: TimeInterval
    var endTS: TimeInterval
    var activeSeconds: TimeInterval
    let startBattery: Int
    var endBattery: Int
    var energyWh: Double
    var sawACPower: Bool

    var deltaPercent: Int { endBattery - startBattery }
    var durationSeconds: TimeInterval { max(0, endTS - startTS) }
    var avgWatts: Double? {
        guard kind == .active, activeSeconds >= 10 else { return nil }
        return energyWh / (activeSeconds / 3600.0)
    }
}

struct BatteryUsageSummary: Equatable {
    let lastSleep: BatterySessionRecord?
    let currentActive: BatterySessionRecord?
    let recentSessions: [BatterySessionRecord]

    static let empty = BatteryUsageSummary(lastSleep: nil, currentActive: nil, recentSessions: [])
}

enum PowerRankPeriod: String, Equatable {
    case realtime = "实时"
    case tenMinutes = "近 10 分钟"
    case oneHour = "近 1 小时"
    case oneDay = "近 1 天"
}

struct AppEnergyRankItem: Identifiable {
    let id: String
    let displayName: String
    let iconPath: String?
    var icon: NSImage?
    let energyWh: Double
    let avgWatts: Double
    let activeSeconds: TimeInterval
    let sharePercent: Double
}

struct PowerAverages: Equatable {
    let avg10m: Double?
    let span10mSeconds: TimeInterval
    let avg1h: Double?
    let span1hSeconds: TimeInterval
    let avg24h: Double?
    let span24hSeconds: TimeInterval

    static let empty = PowerAverages(
        avg10m: nil, span10mSeconds: 0,
        avg1h: nil, span1hSeconds: 0,
        avg24h: nil, span24hSeconds: 0
    )
}

/// 极轻量整机功耗历史统计器（复用每 3 秒 SMC 采样，不新增硬件读取）：
/// - 近 1 小时保留 3 秒精细样本（≤1200 条，约 19 KB）
/// - 近 24 小时按 1 分钟聚合桶存储（≤1440 个，约 34 KB）
/// - 每 5 分钟及退出时异步落盘，重启电脑不丢统计
final class PowerHistoryStore {
    private struct FineSample: Codable {
        let ts: TimeInterval
        let watts: Double
    }

    private struct MinuteBucket: Codable {
        let minuteIndex: Int64   // Int64(ts / 60)
        var sumWatts: Double
        var count: Int
    }

    private struct AppMeta: Codable {
        var displayName: String
        var iconPath: String?
    }

    private struct AppFineSlice: Codable {
        let ts: TimeInterval
        let dt: Double
        let appJoules: [String: Double]
    }

    private struct AppMinuteEnergyBucket: Codable {
        let minuteIndex: Int64
        var appJoules: [String: Double]
        var appActiveSec: [String: Double]
        var windowActiveSec: Double
    }

    private struct DiskPayload: Codable {
        let fineSamples: [FineSample]
        let minuteBuckets: [MinuteBucket]
        let appFineSlices: [AppFineSlice]?
        let appMinuteBuckets: [AppMinuteEnergyBucket]?
        let appMetas: [String: AppMeta]?
        let appEnergyModelVersion: Int?
        let idleBaselineWatts: Double?
        let batteryHistory: [BatterySessionRecord]?
        let currentActiveSession: BatterySessionRecord?
        let pendingSleepStartTS: TimeInterval?
        let pendingSleepStartBattery: Int?
        let pendingSleepSawAC: Bool?
    }

    private static let currentAppEnergyModelVersion = 2
    /// 少于 3 分钟的短暂自动小睡不作为正式“上次休眠”冲刷历史，也不打断本次使用统计
    private static let meaningfulSleepMinSeconds: TimeInterval = 180.0

    private var fineSamples: [FineSample] = []
    private var minuteBuckets: [MinuteBucket] = []
    private var appFineSlices: [AppFineSlice] = []
    private var appMinuteBuckets: [AppMinuteEnergyBucket] = []
    private var appMetas: [String: AppMeta] = [:]
    private var batteryHistory: [BatterySessionRecord] = []
    private var currentActiveSession: BatterySessionRecord?
    private var pendingSleepStartTS: TimeInterval?
    private var pendingSleepStartBattery: Int?
    private var pendingSleepSawAC: Bool = false
    private var lastBrightSampleTS: TimeInterval?
    private var lastBrightBattery: Int?
    private var lastBrightSawAC: Bool = false
    private var lastAppRecordTS: TimeInterval?
    private var lastPersistTime: Date = .distantPast
    /// 自适应整机亮屏待机底噪估算（屏幕背光 + 内存静态供电 + 无线待机等，单位 W）
    private(set) var idleBaselineWatts: Double = 5.5

    private let storageURL: URL

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let dir = appSupport.appendingPathComponent("PowerGuard", isDirectory: true)
        self.storageURL = dir.appendingPathComponent("power_history.json")
        loadFromDisk()
    }

    /// 记录一次整机功耗读数并返回最新三档均值
    func record(watts: Double, at date: Date = Date()) -> PowerAverages {
        let nowTS = date.timeIntervalSince1970

        if watts > 0.1 && watts < 300.0 {
            fineSamples.append(FineSample(ts: nowTS, watts: watts))

            let minuteIdx = Int64(floor(nowTS / 60.0))
            if let last = minuteBuckets.last, last.minuteIndex == minuteIdx {
                minuteBuckets[minuteBuckets.count - 1].sumWatts += watts
                minuteBuckets[minuteBuckets.count - 1].count += 1
            } else {
                minuteBuckets.append(MinuteBucket(minuteIndex: minuteIdx, sumWatts: watts, count: 1))
            }
        }

        // 修剪过期数据：fineSamples 保留 1 小时，minuteBuckets 保留 24 小时
        let cutoff1h = nowTS - 3600.0
        if fineSamples.count > 1250 || (fineSamples.first.map { $0.ts < cutoff1h } ?? false) {
            fineSamples.removeAll { $0.ts < cutoff1h }
        }

        let cutoffMin24h = Int64(floor((nowTS - 86400.0) / 60.0))
        if minuteBuckets.count > 1500 || (minuteBuckets.first.map { $0.minuteIndex < cutoffMin24h } ?? false) {
            minuteBuckets.removeAll { $0.minuteIndex < cutoffMin24h }
        }

        // 每 60 秒节流落盘一次，避免异常退出丢失大段内存数据
        if date.timeIntervalSince(lastPersistTime) >= 60.0 {
            lastPersistTime = date
            saveToDiskAsync()
        }

        return computeAverages(nowTS: nowTS)
    }

    func currentAverages(at date: Date = Date()) -> PowerAverages {
        computeAverages(nowTS: date.timeIntervalSince1970)
    }

    // MARK: - 休眠与本次使用电量分段追踪（事件驱动 + 复用每 3 秒硬件快照，零额外开销）

    func markSystemWillSleep(batteryPercent: Int, isOnACPower: Bool, at date: Date = Date()) {
        let nowTS = date.timeIntervalSince1970
        let validBatt = (batteryPercent > 0 && batteryPercent <= 100) ? batteryPercent : (lastBrightBattery ?? currentActiveSession?.endBattery ?? 0)
        guard validBatt > 0 else {
            flushSync()
            return
        }

        if pendingSleepStartTS == nil {
            pendingSleepStartTS = nowTS
            pendingSleepStartBattery = validBatt
            pendingSleepSawAC = isOnACPower
        } else if isOnACPower {
            pendingSleepSawAC = true
        }
        flushSync()
    }

    func recordBatterySample(
        watts: Double,
        batteryPercent: Int,
        isOnACPower: Bool,
        isDisplayAsleep: Bool,
        at date: Date = Date()
    ) -> BatteryUsageSummary {
        guard batteryPercent > 0 && batteryPercent <= 100 else {
            return batteryUsageSummary()
        }
        let nowTS = date.timeIntervalSince1970

        // 1. 屏幕处于熄灭/DarkWake 状态：绝不把半夜 2 秒系统暗唤醒误当成开盖，也不冲刷休眠起点
        if isDisplayAsleep {
            if pendingSleepStartTS != nil {
                if isOnACPower { pendingSleepSawAC = true }
                return batteryUsageSummary()
            }
            if var active = currentActiveSession {
                active.endTS = nowTS
                active.endBattery = batteryPercent
                if isOnACPower { active.sawACPower = true }
                currentActiveSession = active
            }
            return batteryUsageSummary()
        }

        // 2. 屏幕亮起状态：先检查是否刚从休眠唤醒（优先用 willSleep 通知，辅以 ≥3 分钟时间断层兜底）
        var resolvedSleepStartTS: TimeInterval?
        var resolvedSleepStartBatt: Int?
        var resolvedSleepSawAC = false

        if let pStart = pendingSleepStartTS, let pBatt = pendingSleepStartBattery {
            resolvedSleepStartTS = pStart
            resolvedSleepStartBatt = pBatt
            resolvedSleepSawAC = pendingSleepSawAC
            pendingSleepStartTS = nil
            pendingSleepStartBattery = nil
            pendingSleepSawAC = false
        } else if let prevTS = lastBrightSampleTS,
                  let prevBatt = lastBrightBattery,
                  nowTS - prevTS >= Self.meaningfulSleepMinSeconds {
            resolvedSleepStartTS = prevTS
            resolvedSleepStartBatt = prevBatt
            resolvedSleepSawAC = lastBrightSawAC
        }

        if let sStart = resolvedSleepStartTS, let sBatt = resolvedSleepStartBatt {
            let sleepDuration = max(0, nowTS - sStart)
            if sleepDuration >= Self.meaningfulSleepMinSeconds {
                // 封存前一段有效使用记录（至少持续 30 秒才保留，避免噪声碎片）
                if let prevActive = currentActiveSession, prevActive.activeSeconds >= 30 {
                    batteryHistory.append(prevActive)
                }
                // 休眠期间只要合盖时插电、暗唤醒时插电、或电量反向升高，则标记为期间接过电源
                let sleepUsedAC = resolvedSleepSawAC || (batteryPercent > sBatt)
                let sleepRecord = BatterySessionRecord(
                    id: "sleep-\(Int64(sStart))",
                    kind: .sleep,
                    startTS: sStart,
                    endTS: nowTS,
                    activeSeconds: sleepDuration,
                    startBattery: sBatt,
                    endBattery: batteryPercent,
                    energyWh: 0,
                    sawACPower: sleepUsedAC
                )
                batteryHistory.append(sleepRecord)
                if batteryHistory.count > 12 {
                    batteryHistory.removeFirst(batteryHistory.count - 12)
                }
                // 开启新一轮“本次使用”
                currentActiveSession = BatterySessionRecord(
                    id: "active-\(Int64(nowTS))",
                    kind: .active,
                    startTS: nowTS,
                    endTS: nowTS,
                    activeSeconds: 0,
                    startBattery: batteryPercent,
                    endBattery: batteryPercent,
                    energyWh: 0,
                    sawACPower: isOnACPower
                )
                lastBrightSampleTS = nowTS
                lastBrightBattery = batteryPercent
                lastBrightSawAC = isOnACPower
                saveToDiskAsync()
                return batteryUsageSummary()
            }
        }

        // 3. 持续亮屏使用中：复用每 3 秒硬件采样累加活跃时长与消耗 Wh
        if var active = currentActiveSession {
            let rawDT = lastBrightSampleTS.map { nowTS - $0 } ?? 3.0
            let dt: Double = (rawDT >= 0.5 && rawDT <= 15.0) ? rawDT : 3.0
            active.endTS = nowTS
            active.activeSeconds += dt
            if watts > 0.1 && watts < 300.0 {
                active.energyWh += watts * dt / 3600.0
            }
            active.endBattery = batteryPercent
            if isOnACPower { active.sawACPower = true }
            currentActiveSession = active
        } else {
            currentActiveSession = BatterySessionRecord(
                id: "active-\(Int64(nowTS))",
                kind: .active,
                startTS: nowTS,
                endTS: nowTS,
                activeSeconds: 0,
                startBattery: batteryPercent,
                endBattery: batteryPercent,
                energyWh: 0,
                sawACPower: isOnACPower
            )
        }

        lastBrightSampleTS = nowTS
        lastBrightBattery = batteryPercent
        lastBrightSawAC = isOnACPower
        return batteryUsageSummary()
    }

    func batteryUsageSummary() -> BatteryUsageSummary {
        let lastSleep = batteryHistory.last { $0.kind == .sleep }
        var combined: [BatterySessionRecord] = []
        if let active = currentActiveSession {
            combined.append(active)
        }
        combined.append(contentsOf: batteryHistory.reversed())
        if combined.count > 8 {
            combined = Array(combined.prefix(8))
        }
        return BatteryUsageSummary(
            lastSleep: lastSleep,
            currentActive: currentActiveSession,
            recentSessions: combined
        )
    }

    /// 按整机 SMC 动态功耗（扣除自适应亮屏待机底噪）向各活跃应用进程树加权归因估算瓦数。
    /// 解决 Apple Silicon `ri_energy_nj` 仅计纯 CPU 核耗、漏计 GPU / 内存总线提频 / WindowServer 连带功耗导致的体感落差。
    func attributeSystemPower(groups: inout [AppGroupMetrics], systemWatts: Double) {
        guard !groups.isEmpty else { return }

        var totalRawCPUWatts = 0.0
        var totalGPUPercent = 0.0
        var totalCPUPercent = 0.0
        var scores = [Double](repeating: 0, count: groups.count)
        var totalScore = 0.0

        for i in 0..<groups.count {
            let g = groups[i]
            totalRawCPUWatts += g.watts
            totalGPUPercent += g.gpuPercent
            totalCPUPercent += g.cpuPercent
            // 综合活跃权重（映射到等价瓦数量级）：纯 CPU 核耗 + GPU 渲染估算 + 小核/多线程 CPU 兜底
            let score = max(0, g.watts) + max(0, g.gpuPercent) * 0.12 + max(0, g.cpuPercent) * 0.015
            scores[i] = score
            totalScore += score
        }

        // 在整机极低负载时缓慢更新亮屏待机底噪基线（限制在 3.5~8.0 W 合理范围）
        if systemWatts >= 2.5 && systemWatts <= 9.5 && totalRawCPUWatts < 0.2 && totalGPUPercent < 3.0 && totalCPUPercent < 15.0 {
            let clamped = min(8.0, max(3.5, systemWatts))
            idleBaselineWatts = idleBaselineWatts * 0.90 + clamped * 0.10
        }

        guard systemWatts > 0.2, totalScore > 0.001 else {
            for i in 0..<groups.count {
                groups[i].estimatedSystemWatts = groups[i].watts
            }
            return
        }

        // 可归因的整机软件动态增量：扣除屏幕与硬件待机底噪，并用饱和函数防止极低活跃度时把硬件波动硬扣给闲置软件
        let effectiveBaseline = min(idleBaselineWatts, systemWatts * 0.85)
        let dynamicExcess = max(0.0, systemWatts - effectiveBaseline)
        let activityConfidence = totalScore / (totalScore + 0.15)
        let attributedPool = max(totalRawCPUWatts, dynamicExcess * activityConfidence)

        for i in 0..<groups.count {
            let share = scores[i] / totalScore
            // 保底不低于内核实测纯核耗
            groups[i].estimatedSystemWatts = max(groups[i].watts, attributedPool * share)
        }

        groups.sort { lhs, rhs in
            if abs(lhs.estimatedSystemWatts - rhs.estimatedSystemWatts) > 0.02 {
                return lhs.estimatedSystemWatts > rhs.estimatedSystemWatts
            }
            return lhs.cpuPercent > rhs.cpuPercent
        }
    }

    /// 复用已有进程树采样结果，极轻量累加各应用归因能量消耗（零新增系统调用）
    func recordApps(_ groups: [AppGroupMetrics], at date: Date = Date()) {
        let nowTS = date.timeIntervalSince1970
        let rawDT = lastAppRecordTS.map { nowTS - $0 } ?? 6.0
        // 若刚启动或跨过休眠，截断单次积分步长，绝不把休眠时长乘进能耗
        let dt: Double = (rawDT >= 0.5 && rawDT <= 20.0) ? rawDT : 6.0
        lastAppRecordTS = nowTS

        var sliceJoules: [String: Double] = [:]
        sliceJoules.reserveCapacity(16)

        for g in groups {
            let effectiveW = g.estimatedSystemWatts > 0 ? g.estimatedSystemWatts : g.watts
            // 过滤掉几乎 0 耗电的沉睡进程，极大节省内存与字典开销
            guard effectiveW >= 0.03 && effectiveW < 300.0 else { continue }
            let joules = effectiveW * dt
            sliceJoules[g.id, default: 0] += joules
            appMetas[g.id] = AppMeta(
                displayName: g.displayName,
                iconPath: g.iconPath ?? appMetas[g.id]?.iconPath
            )
        }

        if !sliceJoules.isEmpty {
            appFineSlices.append(AppFineSlice(ts: nowTS, dt: dt, appJoules: sliceJoules))

            let minuteIdx = Int64(floor(nowTS / 60.0))
            if let last = appMinuteBuckets.last, last.minuteIndex == minuteIdx {
                let idx = appMinuteBuckets.count - 1
                appMinuteBuckets[idx].windowActiveSec = min(60.0, appMinuteBuckets[idx].windowActiveSec + dt)
                for (appID, j) in sliceJoules {
                    appMinuteBuckets[idx].appJoules[appID, default: 0] += j
                    appMinuteBuckets[idx].appActiveSec[appID, default: 0] = min(
                        60.0,
                        (appMinuteBuckets[idx].appActiveSec[appID] ?? 0) + dt
                    )
                }
            } else {
                var activeMap: [String: Double] = [:]
                activeMap.reserveCapacity(sliceJoules.count)
                for appID in sliceJoules.keys {
                    activeMap[appID] = min(60.0, dt)
                }
                appMinuteBuckets.append(AppMinuteEnergyBucket(
                    minuteIndex: minuteIdx,
                    appJoules: sliceJoules,
                    appActiveSec: activeMap,
                    windowActiveSec: min(60.0, dt)
                ))
            }
        }

        // 修剪过期数据：appFineSlices 保留 12 分钟，appMinuteBuckets 保留 24 小时
        let cutoff12m = nowTS - 720.0
        if appFineSlices.count > 260 || (appFineSlices.first.map { $0.ts < cutoff12m } ?? false) {
            appFineSlices.removeAll { $0.ts < cutoff12m }
        }

        let cutoffMin24h = Int64(floor((nowTS - 86400.0) / 60.0))
        if appMinuteBuckets.count > 1500 || (appMinuteBuckets.first.map { $0.minuteIndex < cutoffMin24h } ?? false) {
            appMinuteBuckets.removeAll { $0.minuteIndex < cutoffMin24h }
            pruneUnusedMetas()
        }
    }

    /// 按需汇总指定时间窗内各应用的累计耗电排行（从高到低）
    func topAppEnergy(
        for period: PowerRankPeriod,
        at date: Date = Date(),
        limit: Int = 12
    ) -> (items: [AppEnergyRankItem], activeSeconds: TimeInterval) {
        let nowTS = date.timeIntervalSince1970
        var joulesByApp: [String: Double] = [:]
        var activeByApp: [String: Double] = [:]
        var windowActiveSec = 0.0

        switch period {
        case .realtime:
            return ([], 0)

        case .tenMinutes:
            let cutoff = nowTS - 600.0
            for slice in appFineSlices where slice.ts >= cutoff {
                windowActiveSec += slice.dt
                for (id, j) in slice.appJoules {
                    joulesByApp[id, default: 0] += j
                    activeByApp[id, default: 0] += slice.dt
                }
            }
            windowActiveSec = min(600.0, windowActiveSec)

        case .oneHour, .oneDay:
            let windowMinutes: Int64 = (period == .oneHour) ? 60 : 1440
            let nowMin = Int64(floor(nowTS / 60.0))
            let cutoffMin = nowMin - windowMinutes
            for b in appMinuteBuckets where b.minuteIndex >= cutoffMin {
                windowActiveSec += b.windowActiveSec
                for (id, j) in b.appJoules {
                    joulesByApp[id, default: 0] += j
                }
                for (id, sec) in b.appActiveSec {
                    activeByApp[id, default: 0] += sec
                }
            }
            windowActiveSec = min(Double(windowMinutes * 60), windowActiveSec)
        }

        let totalJoules = joulesByApp.values.reduce(0, +)
        guard totalJoules > 0 else { return ([], windowActiveSec) }

        let sorted = joulesByApp.sorted { $0.value > $1.value }.prefix(limit)
        let denomSec = max(1.0, windowActiveSec)

        let items: [AppEnergyRankItem] = sorted.map { id, joules in
            let meta = appMetas[id]
            let fallbackName: String
            if let idx = id.firstIndex(of: ":") {
                fallbackName = String(id[id.index(after: idx)...])
            } else {
                fallbackName = id
            }
            return AppEnergyRankItem(
                id: id,
                displayName: meta?.displayName ?? fallbackName,
                iconPath: meta?.iconPath,
                icon: nil,
                energyWh: joules / 3600.0,
                avgWatts: joules / denomSec,
                activeSeconds: activeByApp[id] ?? 0,
                sharePercent: (joules / totalJoules) * 100.0
            )
        }
        return (items, windowActiveSec)
    }

    private func pruneUnusedMetas() {
        var used = Set<String>()
        for s in appFineSlices {
            for k in s.appJoules.keys { used.insert(k) }
        }
        for b in appMinuteBuckets {
            for k in b.appJoules.keys { used.insert(k) }
        }
        if appMetas.count > used.count + 32 {
            appMetas = appMetas.filter { used.contains($0.key) }
        }
    }

    func flushSync() {
        let payload = DiskPayload(
            fineSamples: Array(fineSamples.suffix(1200)),
            minuteBuckets: minuteBuckets,
            appFineSlices: Array(appFineSlices.suffix(240)),
            appMinuteBuckets: appMinuteBuckets,
            appMetas: appMetas,
            appEnergyModelVersion: Self.currentAppEnergyModelVersion,
            idleBaselineWatts: idleBaselineWatts,
            batteryHistory: batteryHistory,
            currentActiveSession: currentActiveSession,
            pendingSleepStartTS: pendingSleepStartTS,
            pendingSleepStartBattery: pendingSleepStartBattery,
            pendingSleepSawAC: pendingSleepSawAC
        )
        writePayload(payload)
    }

    // MARK: - 统计计算

    private func computeAverages(nowTS: TimeInterval) -> PowerAverages {
        let (avg10m, span10m) = computeFineAverage(windowSeconds: 600.0, nowTS: nowTS)
        let (avg1hFine, span1hFine) = computeFineAverage(windowSeconds: 3600.0, nowTS: nowTS)
        let (avg1hBucket, span1hBucket) = computeBucketAverage(windowMinutes: 60, nowTS: nowTS)
        let (avg24h, span24h) = computeBucketAverage(windowMinutes: 1440, nowTS: nowTS)

        // 若刚重启程序不久，fineSamples 覆盖不足但 minuteBuckets 有持久化数据，则优先用覆盖更全的分钟桶算 1 小时均值
        let final1h: Double?
        let finalSpan1h: TimeInterval
        if span1hBucket > span1hFine + 120 {
            final1h = avg1hBucket
            finalSpan1h = span1hBucket
        } else {
            final1h = avg1hFine ?? avg1hBucket
            finalSpan1h = max(span1hFine, span1hBucket)
        }

        return PowerAverages(
            avg10m: avg10m,
            span10mSeconds: span10m,
            avg1h: final1h,
            span1hSeconds: finalSpan1h,
            avg24h: avg24h,
            span24hSeconds: span24h
        )
    }

    private func computeFineAverage(windowSeconds: TimeInterval, nowTS: TimeInterval) -> (Double?, TimeInterval) {
        let cutoff = nowTS - windowSeconds
        var sum = 0.0
        var count = 0
        var activeSpan = 0.0
        var prevTS: TimeInterval?

        for s in fineSamples where s.ts >= cutoff {
            sum += s.watts
            count += 1
            if let p = prevTS {
                let gap = s.ts - p
                if gap > 0 && gap <= 15.0 {
                    activeSpan += gap
                } else {
                    // 跨过休眠/暗唤醒空档，仅计入本次采样自身的 3 秒窗口，绝不把休眠时长混入
                    activeSpan += 3.0
                }
            } else {
                activeSpan += 3.0
            }
            prevTS = s.ts
        }
        guard count > 0 else { return (nil, 0) }
        return (sum / Double(count), min(windowSeconds, activeSpan))
    }

    private func computeBucketAverage(windowMinutes: Int64, nowTS: TimeInterval) -> (Double?, TimeInterval) {
        let nowMin = Int64(floor(nowTS / 60.0))
        let cutoffMin = nowMin - windowMinutes
        var totalWatts = 0.0
        var totalCount = 0
        var activeSeconds = 0.0

        for b in minuteBuckets where b.minuteIndex >= cutoffMin && b.count > 0 {
            totalWatts += b.sumWatts
            totalCount += b.count
            // 按桶内真实采样点数折算活跃秒数（每桶最多 60 秒），避免 2 秒 DarkWake 虚增整分钟
            activeSeconds += min(60.0, Double(b.count) * 3.0)
        }
        guard totalCount > 0 else { return (nil, 0) }
        return (totalWatts / Double(totalCount), min(TimeInterval(windowMinutes * 60), activeSeconds))
    }

    // MARK: - 磁盘持久化

    private func loadFromDisk() {
        guard let data = try? Data(contentsOf: storageURL),
              let payload = try? JSONDecoder().decode(DiskPayload.self, from: data) else {
            return
        }
        let nowTS = Date().timeIntervalSince1970
        let cutoff1h = nowTS - 3600.0
        let cutoff12m = nowTS - 720.0
        let cutoffMin24h = Int64(floor((nowTS - 86400.0) / 60.0))
        self.fineSamples = payload.fineSamples.filter { $0.ts >= cutoff1h }
        self.minuteBuckets = payload.minuteBuckets.filter { $0.minuteIndex >= cutoffMin24h }
        if let base = payload.idleBaselineWatts, base >= 3.5 && base <= 8.0 {
            self.idleBaselineWatts = base
        }
        // 仅在模型版本匹配时加载分应用能耗桶，避免旧纯核耗数据与新整机归因口径混算；整机均值完整保留
        if payload.appEnergyModelVersion == Self.currentAppEnergyModelVersion {
            self.appFineSlices = (payload.appFineSlices ?? []).filter { $0.ts >= cutoff12m }
            self.appMinuteBuckets = (payload.appMinuteBuckets ?? []).filter { $0.minuteIndex >= cutoffMin24h }
            self.appMetas = payload.appMetas ?? [:]
        }
        // 加载休眠与本次使用电池分段记录（向后兼容旧版 JSON）
        self.batteryHistory = Array((payload.batteryHistory ?? []).suffix(12))
        self.currentActiveSession = payload.currentActiveSession
        self.pendingSleepStartTS = payload.pendingSleepStartTS
        self.pendingSleepStartBattery = payload.pendingSleepStartBattery
        self.pendingSleepSawAC = payload.pendingSleepSawAC ?? false
        if let active = self.currentActiveSession {
            self.lastBrightSampleTS = active.endTS
            self.lastBrightBattery = active.endBattery
            self.lastBrightSawAC = active.sawACPower
        }
    }

    private func saveToDiskAsync() {
        let payload = DiskPayload(
            fineSamples: Array(fineSamples.suffix(1200)),
            minuteBuckets: minuteBuckets,
            appFineSlices: Array(appFineSlices.suffix(240)),
            appMinuteBuckets: appMinuteBuckets,
            appMetas: appMetas,
            appEnergyModelVersion: Self.currentAppEnergyModelVersion,
            idleBaselineWatts: idleBaselineWatts,
            batteryHistory: batteryHistory,
            currentActiveSession: currentActiveSession,
            pendingSleepStartTS: pendingSleepStartTS,
            pendingSleepStartBattery: pendingSleepStartBattery,
            pendingSleepSawAC: pendingSleepSawAC
        )
        let url = self.storageURL
        DispatchQueue.global(qos: .background).async {
            Self.writePayload(payload, to: url)
        }
    }

    private func writePayload(_ payload: DiskPayload) {
        Self.writePayload(payload, to: storageURL)
    }

    private static func writePayload(_ payload: DiskPayload, to url: URL) {
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(payload)
            try data.write(to: url, options: .atomic)
        } catch {
            // 忽略磁盘写入异常，不影响核心监控
        }
    }
}
