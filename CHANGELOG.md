# 更新日志（Changelog）

本仓库采用统一版本号管理，记录所有工具的新增、优化与修复。

## [v1.1.0] - 2026-12-22

### 新增工具
- 新增 [`power-guard/`](./power-guard)：免 `sudo` 的 macOS 菜单栏实时功耗监控与异常耗电守护工具（支持 AppleSMC 整机功耗与双风扇转速读取、进程树真实瓦数/GPU/唤醒排行、双轨异常耗电检测、置顶浮动告警与安全终止、电池会话历史统计）。

### 已有工具升级
- 升级 [`dock-toggle/`](./dock-toggle)：新增「平时静默，双击可控」原生状态控制面板（`StatusWindowController.swift`），支持查看状态、引导权限、开关开机自启、暂停/恢复与重启监听、打开日志及退出；LaunchAgent 改用 `--background` 静默自启，并支持动态生成应用图标。
- 升级 [`charge-limit-daemon/`](./charge-limit-daemon)：新增系统休眠 / 熄屏 / 暗唤醒（Dark Wake）期间防误判保护（亮屏唤醒后再复核）与外接显示器热插拔 `0.8s` 防抖逻辑。
- 升级 [`antigravity-hooks/project-sync/`](./antigravity-hooks/project-sync)：全面适配 macOS / Windows 跨平台运行，新增工作区之外 WPS/Office 文档防撞锁、256K 上下文水位提醒（提示 `/compact`）、多窗口 `overview` 全盘进度快照命令与子代理会话识别优化。

## [v1.0.0] - 2026-12-03

### 首发收录（8 个小工具）

- **macOS 效率小工具（6 个）**
  - 新增 [`dock-toggle/`](./dock-toggle)：点击程序坞活跃应用图标 `Cmd + H` 秒藏/秒回，支持企业微信/微信多图标与多开进程。
  - 新增 [`finder-window-guard/`](./finder-window-guard)：新开访达窗口及「打开/另存为」弹窗自动按屏幕比例居中，打开后不抢鼠标，支持内外屏热插拔。
  - 新增 [`charge-limit-daemon/`](./charge-limit-daemon)：按外接显示器或路由器网关自动切换充电上限（80% / 100%），支持一键开启「今日临时充满 100%」。
  - 新增 [`mute-on-unplug/`](./mute-on-unplug)：监听有线 / 蓝牙 / USB 耳机拔出或断开瞬间，立即静音当前输出设备。
  - 新增 [`icloud-backup/`](./icloud-backup)：本地目录单向安全备份到 iCloud，支持写入冷静期、垃圾文件过滤、零回下比对、30 天历史归档及自动释放本地占位。
  - 新增 [`app-hotkey/`](./app-hotkey)：基于原生 Carbon API 的免辅助功能权限全局快捷键工具，默认 `⌥ + Space` 秒呼出指定 App（可自由配置）。

- **Antigravity 实用钩子（2 个）**
  - 新增 [`antigravity-hooks/keep-awake/`](./antigravity-hooks/keep-awake)：Agent 执行任务期间自动调用 `caffeinate` 防系统空闲休眠，结束后自动释放。
  - 新增 [`antigravity-hooks/project-sync/`](./antigravity-hooks/project-sync)：同项目跨窗口进度同步、多窗口与 WPS/Office 文件防撞锁、改前自动本地备份（后悔药）。
