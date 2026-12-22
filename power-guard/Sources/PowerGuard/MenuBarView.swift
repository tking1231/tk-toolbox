import Cocoa
import SwiftUI

private final class MenuBarUIState: ObservableObject {
    @Published var feedbackBanner: String?
    @Published var isBatteryHistoryExpanded: Bool = false
}

struct MenuBarView: View {
    @ObservedObject var coordinator: MonitorCoordinator
    @ObservedObject var settings: MonitorSettings

    @StateObject private var uiState = MenuBarUIState()

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            ScrollView(.vertical, showsIndicators: true) {
                VStack(spacing: 12) {
                    hardwareSummarySection
                    powerAveragesSection
                    batteryUsageSection
                    processListSection
                    if !coordinator.recentAlerts.isEmpty {
                        recentAlertsSection
                    }
                }
                .padding(14)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if let banner = uiState.feedbackBanner {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle.fill")
                        .foregroundColor(.accentColor)
                    Text(banner)
                        .font(.system(size: 11.5))
                        .lineLimit(2)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(Color.accentColor.opacity(0.1))
            }

            Divider()
            footerBar
        }
        .frame(width: 376, height: 520)
    }

    // MARK: - 顶部标题栏

    private var headerBar: some View {
        HStack(spacing: 8) {
            Image(systemName: settings.isMonitoringEnabled ? "bolt.shield.fill" : "bolt.slash.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(settings.isMonitoringEnabled ? .accentColor : .secondary)

            VStack(alignment: .leading, spacing: 1) {
                Text("PowerGuard")
                    .font(.system(size: 13.5, weight: .semibold))
                Text(settings.isMonitoringEnabled
                     ? String(format: "全天候监控中 · 阈值 %.1fW / %.0f分钟", settings.powerThresholdWatts, settings.powerDurationMinutes)
                     : "异常告警已暂停（仅显示硬件读数）")
                    .font(.system(size: 10.5))
                    .foregroundColor(.secondary)
            }

            Spacer()

            Toggle("", isOn: $settings.isMonitoringEnabled)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
                .help("开启或暂停后台异常耗电报警")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    // MARK: - 硬件状态卡片（整机功耗 + 双风扇）

    private var hardwareSummarySection: some View {
        HStack(spacing: 10) {
            // 整机实时功耗卡
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label("整机功耗", systemImage: "bolt.fill")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.secondary)
                    Spacer()
                    Text(coordinator.powerSnapshot.sourceLabel)
                        .font(.system(size: 9.5, weight: .medium))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.primary.opacity(0.06))
                        .clipShape(Capsule())
                        .foregroundColor(.secondary)
                }

                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(String(format: "%.1f", coordinator.powerSnapshot.systemWatts))
                        .font(.system(size: 26, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundColor(powerColor(coordinator.powerSnapshot.systemWatts))
                    Text("W")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.secondary)
                }

                HStack(spacing: 4) {
                    Image(systemName: coordinator.powerSnapshot.isOnACPower
                          ? (coordinator.powerSnapshot.isCharging ? "battery.100.bolt" : "powerplug.fill")
                          : "battery.75")
                        .font(.system(size: 10.5))
                        .foregroundColor(coordinator.powerSnapshot.isOnACPower ? .green : .secondary)
                    Text(powerSourceText)
                        .font(.system(size: 10.5))
                        .foregroundColor(.secondary)
                }
            }
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.045))
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))

            // 散热风扇卡
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label("散热风扇", systemImage: "fanblades.fill")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.secondary)
                    Spacer()
                    Text(coordinator.powerSnapshot.anyFanSpinning ? "运转中" : "静音")
                        .font(.system(size: 9.5, weight: .medium))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background((coordinator.powerSnapshot.anyFanSpinning ? Color.orange : Color.green).opacity(0.14))
                        .foregroundColor(coordinator.powerSnapshot.anyFanSpinning ? .orange : .green)
                        .clipShape(Capsule())
                }

                if coordinator.powerSnapshot.fans.isEmpty {
                    Spacer()
                    Text("未检测到风扇传感器")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                    Spacer()
                } else {
                    VStack(spacing: 6) {
                        ForEach(coordinator.powerSnapshot.fans) { fan in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(fan.name)
                                        .font(.system(size: 10.5))
                                        .foregroundColor(.secondary)
                                    Spacer()
                                    Text("\(Int(round(fan.currentRPM))) RPM")
                                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                }
                                ZStack(alignment: .leading) {
                                    Capsule().fill(Color.primary.opacity(0.08))
                                    Capsule()
                                        .fill(fan.currentRPM > 3500 ? Color.orange : Color.accentColor)
                                        .scaleEffect(x: max(0.001, fan.loadRatio), y: 1.0, anchor: .leading)
                                }
                                .frame(height: 4)
                            }
                        }
                    }
                }
            }
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.045))
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
    }

    private var powerSourceText: String {
        let s = coordinator.powerSnapshot
        if s.isOnACPower {
            return s.isCharging ? "充电中 · \(s.batteryPercent)%" : "电源供电 · \(s.batteryPercent)%"
        }
        return "使用电池 · \(s.batteryPercent)%"
    }

    private func powerColor(_ watts: Double) -> Color {
        if watts >= 35 { return .red }
        if watts >= 20 { return .orange }
        return .primary
    }

    // MARK: - 平均功耗统计条（10 分钟 / 1 小时 / 1 天，点击切换对应时段应用耗电排行）

    private var powerAveragesSection: some View {
        let avgs = coordinator.powerAverages
        return HStack(spacing: 8) {
            AveragePowerPill(
                title: "近 10 分钟",
                watts: avgs.avg10m,
                spanSeconds: avgs.span10mSeconds,
                targetSeconds: 600,
                isSelected: coordinator.selectedRankPeriod == .tenMinutes,
                action: { coordinator.toggleRankPeriod(.tenMinutes) }
            )
            AveragePowerPill(
                title: "近 1 小时",
                watts: avgs.avg1h,
                spanSeconds: avgs.span1hSeconds,
                targetSeconds: 3600,
                isSelected: coordinator.selectedRankPeriod == .oneHour,
                action: { coordinator.toggleRankPeriod(.oneHour) }
            )
            AveragePowerPill(
                title: "近 1 天",
                watts: avgs.avg24h,
                spanSeconds: avgs.span24hSeconds,
                targetSeconds: 86400,
                isSelected: coordinator.selectedRankPeriod == .oneDay,
                action: { coordinator.toggleRankPeriod(.oneDay) }
            )
        }
    }

    // MARK: - 休眠与本次使用续航条（默认紧凑两列，点击展开最近 8 条明细）

    private var batteryUsageSection: some View {
        let usage = coordinator.batteryUsage
        return VStack(spacing: 0) {
            Button {
                uiState.isBatteryHistoryExpanded.toggle()
            } label: {
                HStack(spacing: 0) {
                    // 左栏：上次合盖/休眠掉电
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 4) {
                            Image(systemName: "moon.zzz.fill")
                                .font(.system(size: 9.5))
                                .foregroundColor(.indigo)
                            Text("上次休眠")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundColor(.secondary)
                        }
                        if let sleep = usage.lastSleep {
                            HStack(spacing: 4) {
                                Text("\(sleep.startBattery)%→\(sleep.endBattery)%")
                                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundColor(.primary)
                                BatteryDeltaCapsule(record: sleep)
                            }
                            Text("\(Self.formatHM(sleep.startTS))→\(Self.formatHM(sleep.endTS)) · \(Self.formatCompactDuration(sleep.durationSeconds))")
                                .font(.system(size: 9))
                                .foregroundColor(.secondary.opacity(0.85))
                                .lineLimit(1)
                        } else {
                            Text("等待下次合盖")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundColor(.secondary)
                            Text("休眠 ≥3分钟 自动记录")
                                .font(.system(size: 9))
                                .foregroundColor(.secondary.opacity(0.75))
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
                    .padding(.horizontal, 10)

                    Rectangle()
                        .fill(Color.primary.opacity(0.08))
                        .frame(width: 1)
                        .padding(.vertical, 8)

                    // 右栏：本次开盖使用至今
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 4) {
                            Image(systemName: "sun.max.fill")
                                .font(.system(size: 9.5))
                                .foregroundColor(.orange)
                            Text("本次使用")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundColor(.secondary)
                            Spacer(minLength: 2)
                            Image(systemName: uiState.isBatteryHistoryExpanded ? "chevron.up" : "chevron.down")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundColor(.secondary.opacity(0.7))
                        }
                        if let active = usage.currentActive {
                            HStack(spacing: 4) {
                                Text("\(active.startBattery)%→\(active.endBattery)%")
                                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundColor(.primary)
                                BatteryDeltaCapsule(record: active)
                            }
                            Text(activeSubtitle(for: active))
                                .font(.system(size: 9))
                                .foregroundColor(.secondary.opacity(0.85))
                                .lineLimit(1)
                        } else {
                            Text("统计中...")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundColor(.secondary)
                            Text("复用现有 3 秒采样")
                                .font(.system(size: 9))
                                .foregroundColor(.secondary.opacity(0.75))
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
                    .padding(.horizontal, 10)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(uiState.isBatteryHistoryExpanded ? "点击收起休眠与用电明细" : "点击展开最近休眠与各段使用明细")

            if uiState.isBatteryHistoryExpanded {
                Divider()
                    .padding(.horizontal, 10)
                VStack(spacing: 4) {
                    if usage.recentSessions.isEmpty {
                        Text("暂无历史分段记录")
                            .font(.system(size: 10.5))
                            .foregroundColor(.secondary)
                            .padding(.vertical, 6)
                    } else {
                        ForEach(usage.recentSessions) { rec in
                            let isCurrent = (rec.id == usage.currentActive?.id)
                            HStack(spacing: 6) {
                                Image(systemName: rec.kind == .sleep ? "moon.zzz.fill" : "sun.max.fill")
                                    .font(.system(size: 9.5))
                                    .foregroundColor(rec.kind == .sleep ? .indigo : .orange)
                                    .frame(width: 12)

                                Text(isCurrent
                                     ? "\(Self.formatHM(rec.startTS))–现在"
                                     : "\(Self.formatHM(rec.startTS))–\(Self.formatHM(rec.endTS))")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundColor(.primary)

                                Text(sessionDurationAndWatts(rec))
                                    .font(.system(size: 9.5))
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)

                                Spacer(minLength: 4)

                                Text("\(rec.startBattery)%→\(rec.endBattery)%")
                                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                                    .foregroundColor(.secondary)

                                BatteryDeltaCapsule(record: rec)
                            }
                            .frame(height: 20)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
            }
        }
        .background(Color.primary.opacity(0.045))
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
    }

    private func activeSubtitle(for rec: BatterySessionRecord) -> String {
        let durText = "已用 \(Self.formatCompactDuration(rec.activeSeconds))"
        if let avgW = rec.avgWatts {
            return String(format: "%@ · %.1fW", durText, avgW)
        }
        return "\(Self.formatHM(rec.startTS)) 起 · \(durText)"
    }

    private func sessionDurationAndWatts(_ rec: BatterySessionRecord) -> String {
        if rec.kind == .sleep {
            return "休眠 \(Self.formatCompactDuration(rec.durationSeconds))"
        }
        let dur = Self.formatCompactDuration(rec.activeSeconds)
        if let avgW = rec.avgWatts {
            return String(format: "用 %@ · %.1fW", dur, avgW)
        }
        return "用 \(dur)"
    }

    private static let hmFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private static func formatHM(_ ts: TimeInterval) -> String {
        hmFormatter.string(from: Date(timeIntervalSince1970: ts))
    }

    private static func formatCompactDuration(_ seconds: TimeInterval) -> String {
        let s = max(0, seconds)
        if s < 60 {
            return "\(max(1, Int(round(s))))秒"
        }
        let totalMins = Int(round(s / 60.0))
        if totalMins < 60 {
            return "\(totalMins)分钟"
        }
        let h = totalMins / 60
        let m = totalMins % 60
        if m == 0 {
            return "\(h)小时"
        }
        return "\(h)h\(m)m"
    }

    // MARK: - 能耗排行（实时 / 近 10 分钟 / 近 1 小时 / 近 1 天）

    private var processListSection: some View {
        let period = coordinator.selectedRankPeriod
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                if period == .realtime {
                    Text("应用实时能耗排行（整机归因）")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(.secondary)
                    Spacer()
                    Text("点上方看历史")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary.opacity(0.8))
                } else {
                    Text(periodHeaderTitle(for: period))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(.accentColor)
                        .lineLimit(1)
                    Spacer()
                    HStack(spacing: 5) {
                        Button {
                            settings.rankShowAvgWattsPrimary.toggle()
                        } label: {
                            HStack(spacing: 2) {
                                Image(systemName: "arrow.left.arrow.right")
                                    .font(.system(size: 8.5))
                                Text(settings.rankShowAvgWattsPrimary ? "均 W" : "电量")
                                    .font(.system(size: 10, weight: .medium))
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.primary.opacity(0.07))
                            .foregroundColor(.primary)
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .help(settings.rankShowAvgWattsPrimary
                              ? "当前大字显示平均功率（W），点击切换为累计电量（mWh/Wh）"
                              : "当前大字显示累计电量（mWh/Wh），点击切换为平均功率（W）")

                        Button {
                            coordinator.selectRankPeriod(.realtime)
                        } label: {
                            HStack(spacing: 2) {
                                Image(systemName: "arrow.uturn.backward")
                                    .font(.system(size: 9))
                                Text("实时")
                                    .font(.system(size: 10, weight: .medium))
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.12))
                            .foregroundColor(.accentColor)
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if period == .realtime {
                if coordinator.topApps.isEmpty {
                    HStack {
                        Spacer()
                        ProgressView().controlSize(.small)
                        Text("正在采集首批能耗数据…")
                            .font(.system(size: 11.5))
                            .foregroundColor(.secondary)
                        Spacer()
                    }
                    .padding(.vertical, 18)
                } else {
                    VStack(spacing: 4) {
                        ForEach(coordinator.topApps.prefix(8)) { app in
                            AppMetricRow(
                                app: app,
                                observingSeconds: coordinator.observingDuration(for: app.id),
                                onWhitelist: {
                                    settings.addWhitelist(app.displayName)
                                    showFeedback("已将「\(app.displayName)」加入白名单")
                                },
                                onTerminate: {
                                    coordinator.terminateApp(app) { msg in
                                        showFeedback(msg)
                                    }
                                }
                            )
                        }
                    }
                }
            } else {
                if coordinator.periodRankedApps.isEmpty {
                    HStack {
                        Spacer()
                        Text("正在累积「\(period.rawValue)」分应用耗电记录，稍等几秒…")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                        Spacer()
                    }
                    .padding(.vertical, 18)
                } else {
                    VStack(spacing: 4) {
                        ForEach(coordinator.periodRankedApps) { item in
                            PeriodEnergyRow(
                                item: item,
                                showAvgWattsPrimary: settings.rankShowAvgWattsPrimary
                            )
                        }
                    }
                }
            }
        }
    }

    // MARK: - 最近告警历史

    private var recentAlertsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("最近提醒记录")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundColor(.secondary)

            VStack(spacing: 4) {
                ForEach(coordinator.recentAlerts.prefix(3)) { item in
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
                            .foregroundColor(.orange)
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 5) {
                                Text(item.app.displayName)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .lineLimit(1)
                                if let res = item.resolution {
                                    Text(res)
                                        .font(.system(size: 9.5))
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 1)
                                        .background(Color.primary.opacity(0.07))
                                        .clipShape(Capsule())
                                }
                            }
                            Text(timeText(item.createdAt) + " · " + item.reasons.map(\.rawValue).joined(separator: "/"))
                                .font(.system(size: 10))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.primary.opacity(0.035))
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                }
            }
        }
    }

    private func timeText(_ date: Date) -> String {
        Self.timeFormatter.string(from: date)
    }

    private func periodHeaderTitle(for period: PowerRankPeriod) -> String {
        let target: TimeInterval
        switch period {
        case .realtime: return "应用实时能耗排行（整机归因）"
        case .tenMinutes: target = 600
        case .oneHour: target = 3600
        case .oneDay: target = 86400
        }
        let sec = coordinator.periodActiveSeconds
        if sec <= 0 {
            return "\(period.rawValue)排行（采集中）"
        }
        if sec >= target * 0.85 {
            return "\(period.rawValue)耗电排行（归因）"
        }
        let hint: String
        if sec < 60 {
            hint = "\(max(1, Int(round(sec))))秒"
        } else if sec < 3600 {
            hint = "\(Int(round(sec / 60.0)))分钟"
        } else {
            hint = String(format: "%.1f小时", sec / 3600.0)
        }
        return "\(period.rawValue)排行 · 已录 \(hint)"
    }

    // MARK: - 底部工具栏

    private var footerBar: some View {
        HStack(spacing: 10) {
            Button {
                coordinator.triggerSimulatedAlert()
            } label: {
                Label("测试弹窗", systemImage: "bell.badge")
                    .font(.system(size: 11.5))
            }
            .buttonStyle(.borderless)
            .help("弹出一个安全的模拟异常耗电提醒，不会真实关闭任何进程")

            Spacer()

            Button {
                coordinator.openSettings()
            } label: {
                Label("设置", systemImage: "gearshape")
                    .font(.system(size: 11.5))
            }
            .buttonStyle(.borderless)

            Button {
                NSApplication.shared.terminate(nil)
            } label: {
                Text("退出")
                    .font(.system(size: 11.5))
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    private func showFeedback(_ text: String) {
        uiState.feedbackBanner = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.2) {
            if uiState.feedbackBanner == text {
                uiState.feedbackBanner = nil
            }
        }
    }
}

private struct AppMetricRow: View {
    let app: AppGroupMetrics
    let observingSeconds: TimeInterval?
    let onWhitelist: () -> Void
    let onTerminate: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            if let ic = app.icon {
                Image(nsImage: ic)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 20, height: 20)
            } else {
                Image(systemName: "terminal.fill")
                    .font(.system(size: 13))
                    .foregroundColor(.secondary)
                    .frame(width: 20, height: 20)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(app.displayName)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                    if app.processCount > 1 {
                        Text("×\(app.processCount)")
                            .font(.system(size: 9.5))
                            .foregroundColor(.secondary)
                    }
                }
                HStack(spacing: 4) {
                    if app.isFrontmost {
                        BadgeTag(text: "前台", color: .blue)
                    } else if app.isWhitelisted {
                        BadgeTag(text: "白名单", color: .green)
                    } else if app.isSystemProtected {
                        BadgeTag(text: "系统", color: .gray)
                    } else if let obs = observingSeconds {
                        BadgeTag(text: "观察 \(Int(obs))s", color: .orange)
                    }
                    if app.gpuPercent >= 10 {
                        BadgeTag(text: String(format: "GPU %.0f%%", app.gpuPercent), color: .purple)
                    }
                    if app.isPreventingSleep && !app.isFrontmost {
                        BadgeTag(text: "防休眠", color: .orange)
                    }
                    if app.idleWakeupsPerSec >= 100 && !app.isFrontmost {
                        BadgeTag(text: String(format: "唤醒 %.0f/s", app.idleWakeupsPerSec), color: .orange)
                    }
                }
                .frame(height: 14, alignment: .leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .trailing, spacing: 1) {
                let displayWatts = app.estimatedSystemWatts > 0 ? app.estimatedSystemWatts : app.watts
                Text(String(format: "~%.2f W", displayWatts))
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(displayWatts >= 5.0 ? .orange : .primary)
                Text(String(format: "CPU %.1f%%", app.cpuPercent))
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundColor(.secondary)
            }
            .frame(width: 72, alignment: .trailing)
            .help(String(
                format: "整机动态归因估算 ~%.2f W（CPU 核耗 %.2f W · CPU %.1f%% · GPU %.0f%%）",
                app.estimatedSystemWatts > 0 ? app.estimatedSystemWatts : app.watts,
                app.watts,
                app.cpuPercent,
                app.gpuPercent
            ))

            if !app.isSystemProtected {
                Menu {
                    if !app.isWhitelisted {
                        Button("加入白名单（不再报警）", action: onWhitelist)
                    }
                    Button("立即停止进程树", role: .destructive, action: onTerminate)
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 13))
                        .foregroundColor(.secondary)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: 18, height: 18)
                .help("对「\(app.displayName)」执行白名单或停止操作")
            } else {
                Color.clear
                    .frame(width: 18, height: 18)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 44)
        .background(Color.primary.opacity(0.035))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

private struct PeriodEnergyRow: View {
    let item: AppEnergyRankItem
    let showAvgWattsPrimary: Bool

    var body: some View {
        HStack(spacing: 8) {
            if let ic = item.icon {
                Image(nsImage: ic)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 20, height: 20)
            } else {
                Image(systemName: "terminal.fill")
                    .font(.system(size: 13))
                    .foregroundColor(.secondary)
                    .frame(width: 20, height: 20)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Text(item.displayName)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(String(format: "%.0f%%", item.sharePercent))
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .foregroundColor(.secondary)
                }

                // 零 GeometryReader 纯 GPU 缩放进度条，丝滑无布局抖动
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.07))
                    Capsule()
                        .fill(item.sharePercent >= 35 ? Color.orange : Color.accentColor)
                        .scaleEffect(x: max(0.02, min(1.0, item.sharePercent / 100.0)), y: 1.0, anchor: .leading)
                }
                .frame(height: 3.5)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .trailing, spacing: 1) {
                if showAvgWattsPrimary {
                    Text(String(format: "~%.2f W", item.avgWatts))
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(item.avgWatts >= 5.0 ? .orange : .primary)
                    Text(formattedEnergy(item.energyWh))
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundColor(.secondary)
                } else {
                    Text(formattedEnergy(item.energyWh))
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(item.avgWatts >= 5.0 ? .orange : .primary)
                    Text(String(format: "~%.2f W", item.avgWatts))
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundColor(.secondary)
                }
            }
            .frame(width: 78, alignment: .trailing)
            .help(String(format: "按整机动态功耗加权归因估算：均 ~%.2f W，累计 %@（占已归因软件 %.1f%%）", item.avgWatts, formattedEnergy(item.energyWh), item.sharePercent))
        }
        .padding(.horizontal, 8)
        .frame(height: 44)
        .background(Color.primary.opacity(0.035))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func formattedEnergy(_ wh: Double) -> String {
        if wh >= 1.0 {
            return String(format: "%.2f Wh", wh)
        }
        let mwh = wh * 1000.0
        if mwh >= 10.0 {
            return String(format: "%.0f mWh", mwh)
        }
        return String(format: "%.1f mWh", mwh)
    }
}

private struct AveragePowerPill: View {
    let title: String
    let watts: Double?
    let spanSeconds: TimeInterval
    let targetSeconds: TimeInterval
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Text(title)
                    .font(.system(size: 10, weight: isSelected ? .semibold : .medium))
                    .foregroundColor(isSelected ? .accentColor : .secondary)

                if let w = watts {
                    Text(String(format: "%.1f W", w))
                        .font(.system(size: 13.5, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundColor(w >= 25 ? .orange : .primary)
                } else {
                    Text("-- W")
                        .font(.system(size: 13.5, weight: .semibold, design: .rounded))
                        .foregroundColor(.secondary)
                }

                Text(coverageHint)
                    .font(.system(size: 9))
                    .foregroundColor(isSelected ? .accentColor.opacity(0.85) : .secondary.opacity(0.75))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .padding(.horizontal, 4)
            .background(isSelected ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.04))
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(isSelected ? Color.accentColor.opacity(0.65) : Color.clear, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(isSelected ? "点击返回应用实时能耗排行" : "点击查看\(title)各应用耗电从高到低排行")
    }

    private var coverageHint: String {
        guard watts != nil, spanSeconds > 0 else { return "采集中" }
        if spanSeconds >= targetSeconds * 0.85 {
            return "平均功耗"
        }
        if spanSeconds < 60 {
            return "已采 \(max(1, Int(round(spanSeconds))))秒"
        }
        let mins = Int(round(spanSeconds / 60.0))
        if mins < 60 {
            return "已采 \(mins)分钟"
        }
        let hours = spanSeconds / 3600.0
        return String(format: "已采 %.1f小时", hours)
    }
}

private struct BatteryDeltaCapsule: View {
    let record: BatterySessionRecord

    var body: some View {
        let info = displayInfo
        Text(info.text)
            .font(.system(size: 9, weight: .semibold, design: .monospaced))
            .padding(.horizontal, 4.5)
            .padding(.vertical, 1)
            .background(info.color.opacity(0.15))
            .foregroundColor(info.color)
            .clipShape(Capsule())
    }

    private var displayInfo: (text: String, color: Color) {
        let delta = record.deltaPercent
        if delta > 0 {
            return ("+\(delta)%", .green)
        }
        if delta == 0 {
            if record.sawACPower {
                return ("插电", .green)
            }
            return ("0%", .green)
        }
        // 掉电情况
        let drop = -delta
        if record.kind == .sleep {
            return ("-\(drop)%", drop >= 3 ? .orange : .secondary)
        }
        return ("-\(drop)%", .primary)
    }
}

private struct BadgeTag: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.system(size: 9, weight: .medium))
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(color.opacity(0.15))
            .foregroundColor(color)
            .clipShape(Capsule())
    }
}
