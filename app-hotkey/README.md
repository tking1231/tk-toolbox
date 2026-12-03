# app-hotkey（免辅助功能权限的原生全局快捷键启动器）

基于 macOS 原生 Carbon `RegisterEventHotKey` API 实现的极简全局热键工具：按下自定义组合键（默认 **`⌥ + Space`**）瞬间将指定 App（默认 **`Reminders` 提醒事项**）带到前台。

## 为什么做这个工具？

常见的快捷键工具（如 Hammerspoon、skhd）需要通过 `CGEventTap` 全局监听键盘事件，必须在「系统设置 → 辅助功能」中授予完整的键盘监控权限。

`app-hotkey` 直接调用系统底层热键注册接口：

- **免辅助功能权限**：不需要任何隐私或输入监控权限，拿来就能跑。
- **零存在感**：进程转为 `UIElement`，不占 Dock 栏图标，也不出现在“最近使用的应用程序”或 `Cmd+Tab` 切换列表里。
- **单实例防冲突**：内置 `flock` 文件锁，防止重复启动抢占同一个热键。

---

## 一键安装

```zsh
cd app-hotkey
chmod +x install.sh uninstall.sh
./install.sh
```

安装完成后即刻生效并注册开机自启，此时按下 **`⌥ + Space`** 就会直接呼出「提醒事项」。

---

## 自定义目标 App 与快捷键

编辑 `~/.config/app-hotkey/config.json`（参考 [`config.example.json`](./config.example.json)）：

```json
{
  "target_app": "Reminders",
  "keycode": 49,
  "modifiers": 2048,
  "hide_from_dock": true
}
```

### 常用修饰键（`modifiers`，可相加组合）

| 按键 | 数值 |
|---|---|
| `Command (⌘)` | `256` |
| `Shift (⇧)` | `512` |
| `Option (⌥)` | `2048` |
| `Control (⌃)` | `4096` |

> 示例：`⌥ + ⌘` = `2048 + 256 = 2304`；`⌃ + ⌥` = `4096 + 2048 = 6144`。

### 常见虚拟键码（`keycode` 速查）

| 按键 | `keycode` | 按键 | `keycode` |
|---|---|---|---|
| `Space`（空格） | `49` | `Return`（回车） | `36` |
| `Tab` | `48` | `Escape` | `53` |
| `A` / `S` / `D` / `F` | `0` / `1` / `2` / `3` | `R` / `N` / `T` / `M` | `15` / `45` / `17` / `46` |
| `1` / `2` / `3` / `4` | `18` / `19` / `20` / `21` | `,` / `.` / `/` | `43` / `47` / `44` |

### 修改配置后重启生效

```zsh
launchctl kickstart -k "gui/$(id -u)/com.local.app-hotkey"
```

---

## 命令行调试与日志

```zsh
# 查看帮助（支持临时命令行参数覆盖配置）
/usr/bin/python3 ~/.local/bin/app_hotkey.py --help

# 查看触发日志与运行日志
tail -n 30 ~/.local/state/app-hotkey/trigger.log
cat ~/.local/state/app-hotkey/hotkey.log
```

## 彻底卸载

```zsh
./uninstall.sh
```
