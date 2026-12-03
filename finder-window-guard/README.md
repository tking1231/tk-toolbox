# FinderWindowGuard（访达与打开/保存弹窗固定比例居中守护）

原生 Swift 实现的轻量级 macOS 守护工具（零第三方依赖），用于固定 **Finder（访达）** 窗口及系统 **下载另存为 / 打开文件面板** 的大小并居中显示，支持多屏热插拔自适应与热加载配置。

---

## 一、核心效果

1. **新开即标准比例居中**：
   - 基于当前鼠标所在屏幕的可用工作区（自动扣除菜单栏与 Dock）：
     - **Finder 文件夹窗口**：默认 `finderWidthRatio = 0.7292`、`finderHeightRatio = 0.8429`（例如常见缩放屏 `2304×1296` 下固定为 `1680 × 987` 并居中；MacBook 内屏 `1728×1117` 下自动切换为 `1260 × 914` 并居中）。
     - **下载另存为 / 打开文件面板**：默认 `panelWidthRatio = 0.70`、`panelHeightRatio = 0.80`，自动展开目录树。
2. **存续期自由缩放，关闭重开恢复标准**：
   - 每个 Finder 窗口仅在**新打开时**固定尺寸与居中一次；窗口打开期间可以随意拖拽位置、拉大拉小、新建标签页（`Cmd+T`）或最小化，绝不回弹抢鼠标。
   - 关闭后下次重新打开（包括「下载」目录、`Cmd+N`、浏览器“在访达中显示”），立刻恢复标准居中大小。
3. **精准防误伤**：
   - 自动跳过无工具栏窗口（如 `.dmg` 安装包拖拽引导小窗）、`Cmd+I` 显示简介、设置窗与原生全屏窗口。

---

## 二、环境要求与一键安装

- **系统要求**：macOS 14.0+，已安装 Apple Command Line Tools（系统带 `swiftc` 即可）。

```zsh
cd finder-window-guard
chmod +x install.sh uninstall.sh
./install.sh
```

安装后生成的文件分布：

| 用途 | 路径 |
|---|---|
| 安装后的原生应用包 | `~/Library/Application Support/FinderWindowGuard/FinderWindowGuard.app` |
| 命令行快捷链接 | `~/Library/Application Support/FinderWindowGuard/FinderWindowGuard` |
| 比例配置文件（支持热加载） | `~/Library/Application Support/FinderWindowGuard/config.json` |
| 实时状态快照 | `~/Library/Application Support/FinderWindowGuard/state.json` |
| 运行日志 | `~/Library/Logs/FinderWindowGuard.log` |
| LaunchAgent | `~/Library/LaunchAgents/com.local.FinderWindowGuard.plist` |
| Spotlight 一键归位工具 | `~/Applications/重置访达窗口.app` |

---

## 三、常用操作与自定义配置

### 1. 修改默认窗口比例（保存即生效，无需重启）

编辑 `~/Library/Application Support/FinderWindowGuard/config.json`：

```json
{
  "cascadeOffset" : 0,
  "finderHeightRatio" : 0.8429,
  "finderWidthRatio" : 0.7292,
  "manageSaveOpenPanels" : true,
  "minHeight" : 580,
  "minWidth" : 900,
  "panelHeightRatio" : 0.80,
  "panelWidthRatio" : 0.70,
  "skipToolbarlessWindows" : true,
  "syncNavPanelDefaults" : true
}
```

- `finderWidthRatio` / `finderHeightRatio`：Finder 窗口相对当前屏幕可用区的宽高比例。
- `panelWidthRatio` / `panelHeightRatio`：下载另存为 / 打开文件弹窗相对当前屏幕可用区的宽高比例。
- `cascadeOffset`：默认 `0`（所有新窗严格正中心重合）；如需多个新窗轻微错开可改为 `24` 左右。

### 2. Spotlight 一键归位已打开的窗口

按下 `Cmd + Space`，输入 **`重置访达窗口`** 并回车，即可把屏幕上所有已打开的常规 Finder 窗口瞬间统一归位到标准比例居中尺寸并带到前台（若当时未打开任何 Finder 窗口，会自动新建一个标准居中窗口）。

### 3. 命令行工具

```zsh
# 立即归位所有当前已打开的 Finder 窗口并同步面板尺寸
"$HOME/Library/Application Support/FinderWindowGuard/FinderWindowGuard" --normalize-now

# 仅同步下载/保存/打开面板默认尺寸
"$HOME/Library/Application Support/FinderWindowGuard/FinderWindowGuard" --sync-panels

# 触发后台守护进程自身发起辅助功能权限弹窗注册
"$HOME/Library/Application Support/FinderWindowGuard/FinderWindowGuard" --prompt-ax

# 查看当前屏幕几何、目标尺寸、权限状态与守护状态
"$HOME/Library/Application Support/FinderWindowGuard/FinderWindowGuard" --status
```

---

## 四、系统权限与性能说明

1. **性能与资源消耗（0.0% 闲置 CPU）**：
   - 开启「辅助功能」后，服务运行在**纯事件驱动零轮询模式**（`AXObserver` + 系统通知，彻底关闭定时器），闲置 CPU 占用为 `0.0%`。
   - 即使暂未开启「辅助功能」，切换使用浏览器等其他软件时同样停掉轮询定时器，仅在操作访达期间启用轻量检测。
2. **自动化控制「访达」（必需）**：
   - 安装启动时若系统弹出“FinderWindowGuard 想要控制访达（Finder）”提示，请点击 **允许**（也可在「系统设置 → 隐私与安全性 → 自动化」中确认开启）。
3. **辅助功能（强烈建议开启，用于纯事件驱动零轮询 + 实时拦截各类 App 下载保存弹窗）**：
   - 路径：**系统设置 → 隐私与安全性 → 辅助功能**。
   - 执行 `--prompt-ax` 后系统会自动将 **`FinderWindowGuard`** 加入列表，打开右侧开关即可（开启后 2 秒内自动热切换生效，无需重启）。

---

## 五、查看日志与彻底卸载

- **查看日志**：
  ```zsh
  tail -n 50 ~/Library/Logs/FinderWindowGuard.log
  ```
- **彻底卸载**：
  ```zsh
  ./uninstall.sh
  ```
