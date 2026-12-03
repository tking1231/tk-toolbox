# keep-awake（Antigravity 执行任务期间自动防休眠钩子）

一个轻量的 Antigravity 生命周期 Hook：仅在 Agent 正在执行对话任务期间调用 macOS 原生 `caffeinate -i` 防止系统空闲休眠（仍允许屏幕熄屏/屏保），任务结束或取消后自动释放。

## 特性

- **按会话隔离**：每个 `conversationId` 独立维护临时 PID 文件（`/tmp/antigravity-caffeinate-<uid>/`），多窗口同时跑也不会互相误杀。
- **防异常残留**：单次 `caffeinate` 自带 `3600` 秒超时上限；每次触发顺手清理陈旧失效的 PID 文件。
- **后台仍在跑时不提前释放**：如果主对话结束但还有子 Agent 或后台任务在跑（`fullyIdle == false`），自动续期。
- **秒级响应不阻塞**：脱离标准流与会话组，Hook 毫秒级返回。

## 一键安装

```zsh
cd antigravity-hooks/keep-awake
chmod +x install.sh uninstall.sh
./install.sh
```

脚本会将 `keep_awake_hook.py` 复制到 `~/.gemini/config/scripts/keep-awake-hook.py`，并安全地把 `"keep-awake-while-running"` 合并写入 `~/.gemini/config/hooks.json`（不会覆盖你原有的其他 Hook）。

## 彻底卸载

```zsh
./uninstall.sh
```
