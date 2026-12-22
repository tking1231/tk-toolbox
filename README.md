# tk-toolbox

TK 个人日常自用开发与整理的 **macOS 效率小工具** 及 **Antigravity 实用钩子** 合集。

> [!NOTE]
> **写在前面**：这些工具最初都是为了解决自己平时用 Mac 时遇到的真实小痛点而做的。因为受惠于 GitHub 开源社区良多，所以把它们脱敏整理出来当作一点小小的反哺与备份。**随缘分享、按需自取，精力有限不保证即时维护响应**；如果刚好能帮到你，那就再好不过了。

---

## 工具总览（共 9 个）

### 一、macOS 系统效率工具（7 个）

| 工具目录 | 解决什么痛点 | 技术栈 | 最低要求 | 一句话亮点 |
|---|---|---|---|---|
| [`power-guard/`](./power-guard) | 不知道后台哪个软件在偷电发热或赖占防休眠锁 | SwiftUI + SwiftPM (`IOKit` / `AppleSMC`) | macOS 13+ | 免 `sudo` 菜单栏实时功耗与风扇监控、进程树瓦数排行、双轨异常耗电置顶告警与一键安全终止 |
| [`dock-toggle/`](./dock-toggle) | 点 Dock 图标不能收起当前窗口 | Swift (`CGEventTap` + `AXUIElement`) | macOS 13+ | 点击程序坞当前活跃图标秒藏/秒回（`Cmd + H`），平时静默、双击可唤起状态控制面板，兼容微信/企微多图标 |
| [`finder-window-guard/`](./finder-window-guard) | 访达和下载保存弹窗老是乱飘或太小 | Swift (`AppKit` + `AXObserver`) | macOS 14+ | 新开窗口按屏幕比例居中，打开后自由拖拽不抢鼠标，多屏自适应 |
| [`charge-limit-daemon/`](./charge-limit-daemon) | 在公司插电想限充 80%，出门要充满 100% | Swift + 系统快捷指令 | macOS 14+ | 识别外接显示器或路由器网关自动切换上限，带休眠/暗唤醒防误判，支持一键「临时充满 100%」 |
| [`mute-on-unplug/`](./mute-on-unplug) | 拔掉或断开耳机瞬间外放社死 | C (`CoreAudio` / `AudioToolbox`) | macOS 12+ | 监听有线 / 蓝牙 / USB 耳机断开瞬间自动静音扬声器 |
| [`icloud-backup/`](./icloud-backup) | 想定时备份本地目录到 iCloud 又怕同步删坏源文件 | Python 3 + `launchd` | macOS 12+ | 严格单向只读备份，带冷静期、零回下比对、30 天 `_历史归档` 后悔药 |
| [`app-hotkey/`](./app-hotkey) | 想用全局快捷键秒开常用 App 但不想给辅助功能权限 | Python 3 (原生 `Carbon` API) | macOS 12+ | **免辅助功能权限**注册全局热键，默认 `⌥ + Space` 秒呼出提醒事项 |

### 二、Antigravity 实用钩子（2 个）

| 工具目录 | 解决什么痛点 | 技术栈 | 一句话亮点 |
|---|---|---|---|
| [`antigravity-hooks/keep-awake/`](./antigravity-hooks/keep-awake) | AI 长时间跑任务时 Mac 自动休眠断线 | Python 3 + `caffeinate` | 仅在 Agent 执行任务期间防系统空闲休眠，结束自动释放（带超时兜底） |
| [`antigravity-hooks/project-sync/`](./antigravity-hooks/project-sync) | 同项目多窗口互不知道进度 / 写文件撞车 | Python 3 + SQLite/JSON | 跨平台（macOS/Windows）跨窗口进度同步 + 含工作区外文档的 WPS/Office 防撞锁 + 改前备份 + 256K 上下文提醒 |

---

## 为什么提供「本地一键编译安装」而不是直接发 `.app`？

macOS Gatekeeper 对未经过 Apple 付费开发者账号（\$99/年）签名公证的 `.app` 下载包会直接弹窗拦截（提示“已损坏”或“无法验证开发者”）。

好在合集里的原生工具全部采用 **macOS 系统自带编译器（`swift` / `swiftc` / `clang`）与原生系统框架编写，零第三方依赖**。因此每个工具目录下都自带了 **`install.sh` 一键安装脚本** 和 **`uninstall.sh` 一键卸载脚本**：

1. 源码 100% 透明可见，不用盲信来路不明的二进制文件；
2. 安装脚本会在你本机几秒钟内完成原生编译（天然适配 Apple Silicon / Intel）并注册开机守护；
3. 不想要时运行 `uninstall.sh` 即可干净撤除，不留后台残留。

---

## 快速开始

### 1. 下载代码

方式 A（推荐，方便后续更新）：
```zsh
git clone https://github.com/tking1231/tk-toolbox.git
cd tk-toolbox
```

方式 B（直接网页下载）：
前往右侧 [Releases 页面](https://github.com/tking1231/tk-toolbox/releases) 下载最新版本的 `Source code (zip)` 解压即可。

### 2. 按需挑选工具安装

进入你想用的工具子目录，先看一眼该目录下的 `README.md`（包含前置准备、权限说明和自定义配置），然后执行安装脚本即可，例如：

```zsh
cd power-guard
chmod +x install.sh uninstall.sh
./install.sh
```

> [!TIP]
> **系统编译环境提示**：`power-guard`、`dock-toggle`、`finder-window-guard`、`charge-limit-daemon`、`mute-on-unplug` 在本机编译时需要 Apple Command Line Tools（跑过 `xcode-select --install` 即可）；`icloud-backup`、`app-hotkey` 和两个 Antigravity 钩子使用 macOS 自带 `/usr/bin/python3` 直接运行，无需编译。

---

## 开源协议与免责声明

本项目基于 [MIT License](./LICENSE) 开源。所有工具均按“现状（AS IS）”提供，虽然作者本机长期自用稳定，但仍建议在使用修改系统设置或涉及文件备份的工具前先备份重要数据。
