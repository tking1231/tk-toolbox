import Foundation

/// 双轨异常能耗检测状态机：
/// - 轨道 A（持续高功耗）：后台应用纯 CPU 核耗 >= 设定阈值，或非正常播音/播视频的综合估算功耗 >= max(阈值, 5W) 满设定时长
/// - 轨道 B（隐性空转偷电）：
///   1) 无前台无可见窗口的纯后台应用持续出现 GPU 渲染 / 芯片唤醒风暴 / 异常防休眠锁
///   2) 有可见窗口但退至后台的非前台应用，非正常播音/播视频却持续 GPU >= max(阈值, 25%) 满 3 分钟
///   3) 非前台应用无声赖占防休眠锁
final class AnomalyEngine {
    private struct Tracker {
        var highPowerSince: Date?
        var highPowerGraceMisses: Int = 0
        var windowedGPUSince: Date?
        var windowedGPUGraceMisses: Int = 0
        var stealthSince: Date?
        var stealthGraceMisses: Int = 0
        var lastStealthReasons: Set<AnomalyKind> = []
    }

    private var trackers: [String: Tracker] = [:]
    private(set) var snoozedUntil: [String: Date] = [:]
    private var activeAlertKeys: Set<String> = []

    /// 评估本次采样结果，返回需要立刻弹窗的新增告警列表
    func evaluate(groups: [AppGroupMetrics], settings: MonitorSettings, now: Date = Date()) -> [AnomalyAlert] {
        guard settings.isMonitoringEnabled else {
            trackers.removeAll()
            return []
        }

        let activeKeys = Set(groups.map(\.id))
        // 清理已退出进程的追踪状态
        trackers = trackers.filter { activeKeys.contains($0.key) }
        snoozedUntil = snoozedUntil.filter { $0.value > now }

        let powerThreshold = settings.powerThresholdWatts
        let powerDuration = max(15.0, settings.powerDurationMinutes * 60.0)
        let stealthDuration = max(30.0, settings.stealthDurationMinutes * 60.0)

        var alerts: [AnomalyAlert] = []

        for group in groups {
            // 系统保护 / 白名单 / 正在前台使用的程序直接放行并清零计时
            if group.isSystemProtected || group.isWhitelisted || group.isFrontmost {
                trackers.removeValue(forKey: group.id)
                continue
            }

            // 暂忽略期间或当前已有未关闭弹窗的不重复触发
            if let until = snoozedUntil[group.id], until > now {
                trackers.removeValue(forKey: group.id)
                continue
            }
            if activeAlertKeys.contains(group.id) {
                continue
            }

            var tracker = trackers[group.id] ?? Tracker()
            var triggeredReasons: [AnomalyKind] = []
            var maxSustained: TimeInterval = 0

            // 正常后台有声播放 / 听课 / 视频会议豁免：系统确实正在出声/录音，且该应用正持有防休眠锁
            let isLikelyPlayingMedia = group.isSystemAudioActive && group.isPreventingSleep

            // 轨道 A：持续高功耗（纯 CPU 核耗 >= 设定阈值，或综合估算功耗 >= max(阈值, 5W) 且自身高负荷）
            let estPowerThreshold = max(powerThreshold, 5.0)
            let hitPureCPUPower = group.watts >= powerThreshold
            let hitCombinedPower = !isLikelyPlayingMedia
                && group.estimatedSystemWatts >= estPowerThreshold
                && (group.cpuPercent >= 20.0 || group.gpuPercent >= 20.0)

            let nearPureCPUPower = group.watts >= powerThreshold * 0.75
            let nearCombinedPower = !isLikelyPlayingMedia
                && group.estimatedSystemWatts >= estPowerThreshold * 0.75
                && (group.cpuPercent >= 15.0 || group.gpuPercent >= 15.0)

            if hitPureCPUPower || hitCombinedPower {
                if tracker.highPowerSince == nil {
                    tracker.highPowerSince = now
                }
                tracker.highPowerGraceMisses = 0
                let elapsed = now.timeIntervalSince(tracker.highPowerSince ?? now)
                if elapsed >= powerDuration {
                    triggeredReasons.append(.highPower)
                    maxSustained = max(maxSustained, elapsed)
                }
            } else if (nearPureCPUPower || nearCombinedPower),
                      tracker.highPowerSince != nil,
                      tracker.highPowerGraceMisses < 2 {
                // 允许 2 次短时回落防抖
                tracker.highPowerGraceMisses += 1
            } else {
                tracker.highPowerSince = nil
                tracker.highPowerGraceMisses = 0
            }

            // 轨道 B 扩展：窗口开在桌面后方（非前台）却持续狂烧 GPU（如后台带粒子动画的网页）
            if settings.enableStealthDetection && group.hasVisibleWindow {
                let windowedGPUThreshold = max(settings.gpuThresholdPercent, 25.0)
                if !isLikelyPlayingMedia && group.gpuPercent >= windowedGPUThreshold {
                    if tracker.windowedGPUSince == nil {
                        tracker.windowedGPUSince = now
                    }
                    tracker.windowedGPUGraceMisses = 0
                    let elapsed = now.timeIntervalSince(tracker.windowedGPUSince ?? now)
                    if elapsed >= powerDuration {
                        if !triggeredReasons.contains(.stealthGPU) {
                            triggeredReasons.append(.stealthGPU)
                        }
                        maxSustained = max(maxSustained, elapsed)
                    }
                } else if !isLikelyPlayingMedia,
                          group.gpuPercent >= windowedGPUThreshold * 0.75,
                          tracker.windowedGPUSince != nil,
                          tracker.windowedGPUGraceMisses < 2 {
                    tracker.windowedGPUGraceMisses += 1
                } else {
                    tracker.windowedGPUSince = nil
                    tracker.windowedGPUGraceMisses = 0
                }
            } else {
                tracker.windowedGPUSince = nil
                tracker.windowedGPUGraceMisses = 0
            }

            // 轨道 B：隐性空转偷电
            // 1) 无前台、无可见主窗口的纯后台进程树：检测后台 GPU、唤醒风暴与异常防休眠锁
            // 2) 非前台后台进程树（即使窗口仍开在桌面后方）：检测“无声却假借播放音频/音乐名义赖占防休眠锁”
            if settings.enableStealthDetection {
                var stealthReasons = Set<AnomalyKind>()

                if group.isHeadlessBackground {
                    if group.gpuPercent >= settings.gpuThresholdPercent {
                        stealthReasons.insert(.stealthGPU)
                    }

                    let wakeThreshold = settings.wakeupsThresholdPerSec
                    if group.idleWakeupsPerSec >= wakeThreshold
                        || (group.intrWakeupsPerSec >= wakeThreshold * 12 && group.cpuPercent >= 1.5) {
                        stealthReasons.insert(.wakeupStorm)
                    }
                }

                if settings.enableSleepBlockerDetection && group.isPreventingSleep {
                    let lower = group.assertionNames.joined(separator: " ").lowercased()
                    let isAudioClaim = lower.contains("audio")
                        || lower.contains("voice")
                        || lower.contains("music")
                        || lower.contains("call")
                        || lower.contains("playing")

                    if isAudioClaim {
                        // 交叉校验系统真实音频流：只要系统根本没在播音/录音，不管窗口关没关，持续赖锁都抓现行
                        if !group.isSystemAudioActive {
                            stealthReasons.insert(.phantomAudioSleepBlocker)
                        }
                    } else if group.isHeadlessBackground {
                        // 非音频类防休眠锁保持仅针对纯后台无窗口进程，避免误伤正在下载/备份的可见窗口应用
                        stealthReasons.insert(.sleepBlocker)
                    }
                }

                if !stealthReasons.isEmpty {
                    if tracker.stealthSince == nil {
                        tracker.stealthSince = now
                    }
                    tracker.stealthGraceMisses = 0
                    tracker.lastStealthReasons.formUnion(stealthReasons)

                    let elapsed = now.timeIntervalSince(tracker.stealthSince ?? now)
                    if elapsed >= stealthDuration {
                        for r in tracker.lastStealthReasons {
                            if !triggeredReasons.contains(r) {
                                triggeredReasons.append(r)
                            }
                        }
                        maxSustained = max(maxSustained, elapsed)
                    }
                } else if tracker.stealthSince != nil && tracker.stealthGraceMisses < 2 {
                    tracker.stealthGraceMisses += 1
                } else {
                    tracker.stealthSince = nil
                    tracker.stealthGraceMisses = 0
                    tracker.lastStealthReasons.removeAll()
                }
            } else {
                tracker.stealthSince = nil
                tracker.stealthGraceMisses = 0
                tracker.lastStealthReasons.removeAll()
            }

            trackers[group.id] = tracker

            if !triggeredReasons.isEmpty {
                let summary = buildDetailSummary(app: group, reasons: triggeredReasons, sustained: maxSustained)
                let alert = AnomalyAlert(
                    createdAt: now,
                    app: group,
                    reasons: triggeredReasons,
                    sustainedSeconds: maxSustained,
                    detailSummary: summary,
                    isSimulated: false,
                    resolution: nil
                )
                alerts.append(alert)
                activeAlertKeys.insert(group.id)
                // 触发后清空计时器，避免关闭弹窗后瞬间二次重弹
                trackers.removeValue(forKey: group.id)
            }
        }

        return alerts
    }

    func markAlertDismissed(groupKey: String, snoozeMinutes: Double) {
        activeAlertKeys.remove(groupKey)
        if snoozeMinutes > 0 {
            snoozedUntil[groupKey] = Date().addingTimeInterval(snoozeMinutes * 60.0)
        }
    }

    func clearSnooze(groupKey: String) {
        snoozedUntil.removeValue(forKey: groupKey)
    }

    /// 返回当前正在累计倒计时的嫌疑进程（用于在菜单栏面板中提示“正在观察”）
    func observingDuration(for groupKey: String, now: Date = Date()) -> TimeInterval? {
        guard let t = trackers[groupKey] else { return nil }
        let d1 = t.highPowerSince.map { now.timeIntervalSince($0) } ?? 0
        let d2 = t.windowedGPUSince.map { now.timeIntervalSince($0) } ?? 0
        let d3 = t.stealthSince.map { now.timeIntervalSince($0) } ?? 0
        let best = max(d1, max(d2, d3))
        return best >= 9.0 ? best : nil
    }

    private func buildDetailSummary(app: AppGroupMetrics, reasons: [AnomalyKind], sustained: TimeInterval) -> String {
        let mins = max(1, Int(round(sustained / 60.0)))
        var parts: [String] = []
        if reasons.contains(.highPower) {
            if app.estimatedSystemWatts > max(app.watts * 1.35, app.watts + 0.5) {
                parts.append(String(format: "后台综合耗电约 ~%.1f W（CPU %.0f%% · GPU %.0f%%）", app.estimatedSystemWatts, app.cpuPercent, app.gpuPercent))
            } else {
                parts.append(String(format: "后台持续耗电 %.2f W（CPU %.0f%%）", app.watts, app.cpuPercent))
            }
        }
        if reasons.contains(.stealthGPU) {
            if app.isHeadlessBackground {
                parts.append(String(format: "无窗口后台 GPU 占用 %.0f%%", app.gpuPercent))
            } else {
                parts.append(String(format: "后台窗口持续占用 GPU %.0f%%", app.gpuPercent))
            }
        }
        if reasons.contains(.wakeupStorm) {
            parts.append(String(format: "高频唤醒芯片（%.0f 次/秒）", app.idleWakeupsPerSec))
        }
        if reasons.contains(.sleepBlocker) {
            parts.append("后台持锁阻止系统休眠")
        }
        if reasons.contains(.phantomAudioSleepBlocker) {
            parts.append("未播放声音却持续占用防休眠锁（阻止电脑自动休眠）")
        }
        let procHint = app.processCount > 1 ? "（含 \(app.processCount) 个关联进程）" : ""
        return "\(app.displayName)\(procHint)已持续异常约 \(mins) 分钟：" + parts.joined(separator: "、")
    }
}
