# PowerGuard（macOS 菜单栏实时功耗监控与异常耗电守护）

原生 Swift + SwiftUI 实现的轻量级 macOS 菜单栏工具，**全程免 `sudo`** 直接读取硬件功耗、风扇转速与进程级能耗，第一时间揪出后台偷电、GPU 异常空转或赖占防休眠锁的“电老虎”。

## 核心特性

- **免 `sudo` 硬件级监控**：直接通过 IOKit 读取 AppleSMC 整机实时功耗（`PSTR`）、双风扇转速（`F0Ac`/`F1Ac`）以及 `AppleSmartBattery` 电池电量、供电状态与充放电功率。
- **全系统进程树真实瓦数归因**：采集每个用户进程的真实能量计数（`ri_energy_nj`）、CPU、GPU（`IOAccelerator`）、唤醒频率（Idle/Interrupt Wakeups）、磁盘 I/O 与防休眠断言，并按应用/进程树自动归并排行（支持实时、近 1 小时、今日、近 7 天统计）。
- **双轨异常耗电检测引擎**：
  - **轨道 A（持续高功耗）**：非前台应用纯 CPU 核耗或非正常音视频播放下的综合估算功耗持续超过阈值满设定时长；
  - **轨道 B（隐性空转偷电）**：无可见窗口的后台应用持续 GPU 渲染 / 唤醒风暴 / 赖占防休眠锁，或退至后台的应用持续高 GPU 空转。
- **置顶浮动告警与安全终止**：触发异常时弹出独立原生浮动窗口（不会被专注模式静默吞掉），支持一键安全终止整个进程树（先优雅退出，超时再 `SIGKILL`，内置系统关键进程保护）、稍后提醒 1 小时、或加入永久白名单。
- **电池会话与历史记录**：自动记录亮屏活动与合盖休眠各时段耗电明细，支持在设置页一键预览模拟告警、管理白名单和开关开机自启。

## 环境要求

- macOS 13.0+
- 已安装 Apple Command Line Tools（系统带 `swift` 工具链即可，无需完整 Xcode）
- 零第三方依赖、不联网

## 一键编译安装

```zsh
cd power-guard
chmod +x install.sh uninstall.sh
./install.sh
```

安装脚本会在临时目录完成 Release 编译并动态生成应用图标，默认安装到 `~/Applications/PowerGuard.app` 并注册开机自启（`~/Library/LaunchAgents/com.local.PowerGuard.plist`）。

如需安装到系统级 `/Applications` 目录：

```zsh
INSTALL_DIR=/Applications ./install.sh
```

## 使用与设置

- 安装启动后，顶部菜单栏会显示实时整机功耗（如 `8.4W`）或闪电盾牌图标，点击即可展开能耗看板、分时段应用排行与电池会话记录。
- 点击看板右上角齿轮图标进入 **设置**：可自定义高功耗告警阈值、持续时长、白名单、开机自启，也可以点「模拟告警预览」体验置顶告警面板效果（纯模拟，不会影响任何真实进程）。

## 彻底卸载

```zsh
./uninstall.sh
```
