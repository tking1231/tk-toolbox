import Cocoa
import SwiftUI

private final class SettingsUIState: ObservableObject {
    @Published var launchAtLogin: Bool = LaunchAtLoginManager.isEnabled
    @Published var newWhitelistText: String = ""
}

struct SettingsView: View {
    @ObservedObject var coordinator: MonitorCoordinator
    @ObservedObject var settings: MonitorSettings

    @StateObject private var uiState = SettingsUIState()

    var body: some View {
        TabView {
            rulesTab
                .tabItem {
                    Label("监控规则", systemImage: "slider.horizontal.3")
                }

            generalTab
                .tabItem {
                    Label("菜单栏与通用", systemImage: "menubar.rectangle")
                }

            whitelistTab
                .tabItem {
                    Label("白名单管理", systemImage: "checkmark.shield")
                }
        }
        .padding(16)
        .frame(width: 500, height: 430)
    }

    // MARK: - Tab 1: 监控规则

    private var rulesTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                GroupBox("轨道 A · 持续高功耗告警（按瓦特 W）") {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("单应用（含子进程）触发阈值")
                            Spacer()
                            Text(String(format: "%.1f W", settings.powerThresholdWatts))
                                .font(.system(.body, design: .monospaced))
                                .fontWeight(.semibold)
                                .foregroundColor(.orange)
                        }
                        Slider(value: $settings.powerThresholdWatts, in: 1.0...20.0, step: 0.5)

                        HStack {
                            Text("连续超标持续时间")
                            Spacer()
                            Text("\(Int(settings.powerDurationMinutes)) 分钟")
                                .font(.system(.body, design: .monospaced))
                                .fontWeight(.semibold)
                        }
                        Slider(value: $settings.powerDurationMinutes, in: 1...15, step: 1)

                        Text("说明：正在前台使用的软件自动豁免；你的 MacBook Pro 单个性能核满载约 5W，日常推荐设为 3.0W–5.0W。")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                    .padding(6)
                }

                GroupBox("轨道 B · 隐性后台偷电检测（低 CPU 也能抓）") {
                    VStack(alignment: .leading, spacing: 10) {
                        Toggle("启用隐性空转偷电监控（后台烧 GPU、唤醒风暴、无声赖锁等）", isOn: $settings.enableStealthDetection)

                        if settings.enableStealthDetection {
                            HStack {
                                Text("持续异常触发时长")
                                Spacer()
                                Text("\(Int(settings.stealthDurationMinutes)) 分钟")
                                    .font(.system(.body, design: .monospaced))
                            }
                            Slider(value: $settings.stealthDurationMinutes, in: 2...15, step: 1)

                            HStack {
                                Text("后台 GPU 异常占用阈值")
                                Spacer()
                                Text("\(Int(settings.gpuThresholdPercent))%")
                                    .font(.system(.body, design: .monospaced))
                            }
                            Slider(value: $settings.gpuThresholdPercent, in: 5...50, step: 5)

                            HStack {
                                Text("芯片深度休眠唤醒风暴阈值")
                                Spacer()
                                Text("\(Int(settings.wakeupsThresholdPerSec)) 次/秒")
                                    .font(.system(.body, design: .monospaced))
                            }
                            Slider(value: $settings.wakeupsThresholdPerSec, in: 50...500, step: 25)

                            Toggle("监测后台进程异常持锁阻止系统休眠", isOn: $settings.enableSleepBlockerDetection)
                        }
                    }
                    .padding(6)
                }

                HStack {
                    Button {
                        coordinator.triggerSimulatedAlert()
                    } label: {
                        Label("立即模拟一次异常耗电弹窗", systemImage: "bell.badge.fill")
                    }
                    Spacer()
                }
            }
            .padding(.trailing, 4)
        }
    }

    // MARK: - Tab 2: 菜单栏与通用

    private var generalTab: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox("顶部菜单栏展示（可替代 Stats）") {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("显示整机实时功耗（例如 10.4W）", isOn: $settings.menuBarShowWatts)
                    Toggle("显示散热风扇实时转速（例如 0rpm / 2400rpm）", isOn: $settings.menuBarShowFans)
                    if settings.menuBarShowFans {
                        Toggle("风扇 0 转静音时自动隐藏转速数字（更省顶部空间）", isOn: $settings.menuBarHideIdleFans)
                            .padding(.leading, 20)
                    }
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GroupBox("启动与运行") {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("登录 macOS 时自动启动 PowerGuard", isOn: $uiState.launchAtLogin)
                        .onChange(of: uiState.launchAtLogin) { newValue in
                            LaunchAtLoginManager.setEnabled(newValue)
                        }
                    Text("通过用户级 LaunchAgent 轻量自启，免管理员密码，不写入任何系统核心目录。")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Spacer()
        }
    }

    // MARK: - Tab 3: 白名单管理

    private var whitelistTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("白名单内的应用（如视频剪辑渲染、编译器、虚拟机）即使长时间高耗电也不会弹窗打扰。")
                .font(.system(size: 11.5))
                .foregroundColor(.secondary)

            HStack(spacing: 8) {
                TextField("输入应用名、进程名或 Bundle ID（如 Final Cut Pro / ffmpeg）", text: $uiState.newWhitelistText)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        addEntry()
                    }
                Button("添加") {
                    addEntry()
                }
                .disabled(uiState.newWhitelistText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            List {
                ForEach(settings.whitelist, id: \.self) { entry in
                    HStack {
                        Image(systemName: "checkmark.shield.fill")
                            .foregroundColor(.green)
                            .font(.system(size: 12))
                        Text(entry)
                            .font(.system(size: 12.5))
                        Spacer()
                        Button {
                            settings.removeWhitelist(entry)
                        } label: {
                            Image(systemName: "trash")
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))

            HStack {
                Text("共 \(settings.whitelist.count) 条规则")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                Spacer()
                Button("恢复默认白名单") {
                    settings.resetWhitelist()
                }
            }
        }
    }

    private func addEntry() {
        let trimmed = uiState.newWhitelistText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        settings.addWhitelist(trimmed)
        uiState.newWhitelistText = ""
    }
}
