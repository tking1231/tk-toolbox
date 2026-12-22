# DockToggle

极简 macOS 后台效率小工具：在程序坞（Dock）点击当前活跃应用的图标即可通过系统原生隐藏机制（`Cmd + H`）瞬间收起，再点一次瞬间原样恢复。

## 核心特性

- **平时静默，双击可控**：不占 Dock 图标、不占顶部菜单栏，开机通过 `--background` 静默自启；随时双击 `DockToggle.app`（或在 Spotlight 搜索 `DockToggle`）即可弹出轻量级状态控制面板，一键查看运行与权限状态、开关开机自启、暂停/恢复监听、重启监听、打开日志或彻底退出。
- **零缩放动画秒藏秒回**：直接调用 `NSRunningApplication.hide()`，支持连续快速点击，且不破坏拖拽 Dock 图标排序、长按右键菜单与原生全屏应用。
- **多图标 / 多开进程兼容**：兼容微信与公众号文章窗口、企业微信本体与企微文档等多图标共享宿主场景，点击当前活跃项直接收起，同路径多独立进程互不误伤。
- **可选持久签名**：默认使用系统 Ad-hoc 签名；如果你在钥匙串里自建了本地代码签名证书，支持通过环境变量指定，避免日后重编重新授权。

## 环境要求

- macOS 13.0+
- 已安装 Apple Command Line Tools（系统带 `swiftc` 即可，无需完整 Xcode）

## 一键安装

```zsh
cd dock-toggle
chmod +x install.sh uninstall.sh
./install.sh
```

安装脚本会自动编译原生程序并动态生成图标，默认部署到 `~/Applications/DockToggle.app`（可通过 `INSTALL_DIR=/Applications ./install.sh` 装到系统应用程序目录），并注册 `~/Library/LaunchAgents/com.local.docktoggle.plist` 开机静默自启。

如果你有自己的本地签名证书（可选）：

```zsh
CODESIGN_IDENTITY="你的证书名称" ./install.sh
```

## 权限配置（首次必需）

安装完成后会弹出系统授权提示，请前往：

**系统设置 → 隐私与安全性 → 辅助功能**（部分 macOS 版本显示为 **设备控制和数据访问**）

找到并勾选 **`DockToggle`**。程序每 1.5 秒会自动检测权限状态，打开开关后无需重启即刻生效。

## 常用运维命令

- **打开状态控制面板**：在「应用程序」或 Spotlight 直接打开 `DockToggle.app`（按 `Esc` 或 `Cmd + W` 仅关闭面板，不退出后台监听）。
- **查看运行状态与日志**：
  ```zsh
  ps -eo pid,%cpu,rss,comm | grep DockToggle | grep -v grep
  tail -n 50 ~/Library/Logs/DockToggle.log
  ```
- **彻底卸载**：
  ```zsh
  ./uninstall.sh
  ```
