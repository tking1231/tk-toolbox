import Cocoa
import SwiftUI

enum AlertAction {
    case terminate
    case snoozeOneHour
    case whitelist
    case dismiss
}

/// 置顶原生浮动告警面板，避免被专注模式静默吞掉
final class AlertWindowController: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private let alert: AnomalyAlert
    private let onAction: (AlertAction, @escaping (String) -> Void) -> Void
    private let onDidClose: () -> Void
    private var didResolve = false
    private var didClose = false

    init(
        alert: AnomalyAlert,
        onAction: @escaping (AlertAction, @escaping (String) -> Void) -> Void,
        onDidClose: @escaping () -> Void
    ) {
        self.alert = alert
        self.onAction = onAction
        self.onDidClose = onDidClose
        super.init()
    }

    deinit {
        if let p = panel {
            if Thread.isMainThread {
                p.orderOut(nil)
                p.close()
            } else {
                DispatchQueue.main.async {
                    p.orderOut(nil)
                    p.close()
                }
            }
        }
    }

    func show() {
        let view = AlertPopupView(alert: alert) { [weak self] action, setStatus in
            guard let self = self else { return }
            self.didResolve = true
            self.onAction(action) { [weak self] statusText in
                DispatchQueue.main.async {
                    setStatus(statusText)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { [weak self] in
                        self?.close()
                    }
                }
            }
        } onCloseClick: { [weak self] in
            guard let self = self else { return }
            if !self.didResolve {
                self.didResolve = true
                self.onAction(.dismiss) { _ in }
            }
            self.close()
        }

        let hosting = NSHostingView(rootView: view)
        let fitting = hosting.fittingSize
        let size = NSSize(width: 430, height: max(250, min(320, ceil(fitting.height))))
        hosting.frame = NSRect(origin: .zero, size: size)

        // 使用 borderless + nonactivatingPanel，去掉多余的左上角系统红绿灯标题栏，仅保留卡片右上角关闭按钮
        let p = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.title = alert.isSimulated ? "PowerGuard 模拟异常耗电提醒" : "PowerGuard 异常耗电提醒"
        p.isFloatingPanel = true
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isMovableByWindowBackground = true
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true
        p.contentView = hosting
        p.delegate = self

        // 定位在主屏幕右上角偏下（贴近菜单栏，醒目但不挡画面正中）
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let vf = screen.visibleFrame
            let x = vf.maxX - size.width - 20
            let y = vf.maxY - size.height - 16
            p.setFrameOrigin(NSPoint(x: x, y: y))
        } else {
            p.center()
        }

        self.panel = p
        p.orderFrontRegardless()
        NSSound.beep()
    }

    func close() {
        let performClose = { [weak self] in
            guard let self = self, !self.didClose else { return }
            self.didClose = true
            let p = self.panel
            self.panel = nil
            p?.delegate = nil
            p?.orderOut(nil)
            p?.close()
            self.onDidClose()
        }
        if Thread.isMainThread {
            performClose()
        } else {
            DispatchQueue.main.async(execute: performClose)
        }
    }

    func windowWillClose(_ notification: Notification) {
        if !didResolve {
            didResolve = true
            onAction(.dismiss) { _ in }
        }
        if !didClose {
            didClose = true
            panel = nil
            onDidClose()
        }
    }
}

private final class AlertPopupState: ObservableObject {
    @Published var isBusy = false
    @Published var statusMessage: String?
}

private struct AlertPopupView: View {
    let alert: AnomalyAlert
    let onAction: (AlertAction, @escaping (String) -> Void) -> Void
    let onCloseClick: () -> Void

    @StateObject private var vm = AlertPopupState()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // 顶部标题栏
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.orange.opacity(0.16))
                        .frame(width: 44, height: 44)
                    if let nsIcon = alert.app.icon {
                        Image(nsImage: nsIcon)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 32, height: 32)
                    } else {
                        Image(systemName: "bolt.trianglebadge.exclamationmark.fill")
                            .font(.system(size: 22))
                            .foregroundColor(.orange)
                    }
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(alert.isSimulated ? "模拟异常耗电提醒" : "检测到异常后台耗电")
                            .font(.system(size: 14, weight: .semibold))
                        if alert.isSimulated {
                            Text("测试")
                                .font(.system(size: 10, weight: .medium))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.blue.opacity(0.18))
                                .foregroundColor(.blue)
                                .clipShape(Capsule())
                        }
                    }
                    Text("\(alert.app.displayName)  ·  \(alert.app.processCount) 个进程")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                Button(action: onCloseClick) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 17))
                        .foregroundColor(.secondary.opacity(0.75))
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("关闭提醒（15 分钟内不再提醒该软件）")
            }

            // 异常说明
            Text(alert.detailSummary)
                .font(.system(size: 12.5))
                .foregroundColor(.primary)
                .fixedSize(horizontal: false, vertical: true)

            // 指标卡片条
            let showEstimatedWatts = alert.app.estimatedSystemWatts > max(alert.app.watts * 1.35, alert.app.watts + 0.5)
            HStack(spacing: 8) {
                MetricPill(
                    title: showEstimatedWatts ? "估算功耗" : "实时功耗",
                    value: showEstimatedWatts
                        ? String(format: "~%.1f W", alert.app.estimatedSystemWatts)
                        : String(format: "%.2f W", alert.app.watts),
                    highlight: alert.reasons.contains(.highPower)
                )
                MetricPill(
                    title: "CPU",
                    value: String(format: "%.0f%%", alert.app.cpuPercent),
                    highlight: false
                )
                MetricPill(
                    title: "GPU",
                    value: String(format: "%.0f%%", alert.app.gpuPercent),
                    highlight: alert.reasons.contains(.stealthGPU)
                )
                MetricPill(
                    title: "唤醒/秒",
                    value: String(format: "%.0f", alert.app.idleWakeupsPerSec),
                    highlight: alert.reasons.contains(.wakeupStorm)
                )
            }

            if let msg = vm.statusMessage {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                    Text(msg)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.primary)
                }
                .padding(.vertical, 6)
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.green.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                Text("是否立即停止它在后台的活动？（会一并结束关联子进程）")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)

                // 操作按钮区
                HStack(spacing: 8) {
                    Button {
                        trigger(.terminate)
                    } label: {
                        HStack(spacing: 4) {
                            if vm.isBusy {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "stop.circle.fill")
                            }
                            Text("是，立即停止")
                                .font(.system(size: 12.5, weight: .semibold))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .disabled(vm.isBusy)

                    Button {
                        trigger(.snoozeOneHour)
                    } label: {
                        Text("忽略 1 小时")
                            .font(.system(size: 12))
                            .padding(.vertical, 7)
                            .padding(.horizontal, 6)
                    }
                    .buttonStyle(.bordered)
                    .disabled(vm.isBusy)

                    Button {
                        trigger(.whitelist)
                    } label: {
                        Text("加白名单")
                            .font(.system(size: 12))
                            .padding(.vertical, 7)
                            .padding(.horizontal, 6)
                    }
                    .buttonStyle(.bordered)
                    .disabled(vm.isBusy)
                }
            }
        }
        .padding(18)
        .frame(width: 430)
        .background(.ultraThickMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.orange.opacity(0.45), lineWidth: 1)
        )
    }

    private func trigger(_ action: AlertAction) {
        vm.isBusy = true
        onAction(action) { msg in
            vm.statusMessage = msg
            vm.isBusy = false
        }
    }
}

private struct MetricPill: View {
    let title: String
    let value: String
    let highlight: Bool

    var body: some View {
        VStack(spacing: 2) {
            Text(title)
                .font(.system(size: 10))
                .foregroundColor(.secondary)
            Text(value)
                .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                .foregroundColor(highlight ? .orange : .primary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .background(highlight ? Color.orange.opacity(0.12) : Color.primary.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}
