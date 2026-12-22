# project-sync（Antigravity 跨窗口协同、文件防撞与自动后悔药）

为 Antigravity 打造的本地防撞车与版本保底引擎（**已支持 macOS / Windows 跨平台适配**），零额外模型 Token 消耗、全部状态存放在本机私密目录，不污染你的项目工作区。

## 核心能力

1. **同项目跨窗口进展同步**：
   - 当同一个工作区开了多个 Antigravity 对话窗口时，自动提取隔壁活跃对话的最新精简摘要注入当前上下文（自动跳过子代理/侧支会话，并排除 `~`、桌面、下载、文稿根目录等大杂烩路径）。
2. **多窗口 + 跨目录 WPS/Office 文件防撞锁**：
   - 写入文件前检查是否正被同项目其他对话修改，或被 WPS / Microsoft Office / LibreOffice 打开占用（**同时支持拦截脚本修改工作区之外的外部 Office 文档**，Windows 端采用原生独占读探测），避免互相覆盖或把没保存的文稿顶掉。
3. **改前自动留本地后悔药**：
   - 每次 AI 修改已有文件（含通过脚本命令修改）前，自动在本机备份一份原版；发现用户手动改过文件也会先备份并提示先读取最新版。随时支持按备份 ID 一键还原或创建项目里程碑快照（`99-历史封版/`）。
4. **长会话上下文水位提醒**：
   - 当会话上下文超过 `256K` 阈值时，在用户每发一句新消息的回复末尾提醒趁缓存还热时用 `/compact` 压缩瘦身（同轮多工具调用不刷屏）。

---

## 一键安装（macOS）

```zsh
cd antigravity-hooks/project-sync
chmod +x install.sh uninstall.sh
./install.sh
```

脚本会自动完成三件事：
1. 安装钩子引擎到 `~/.gemini/config/scripts/project-sync-hook.py`；
2. 安装配套技能说明到 `~/.gemini/config/skills/project-ops/SKILL.md`；
3. 安全合并 `"project-sync-guard"` 到 `~/.gemini/config/hooks.json`（保留原有的其他 Hook）。

> [!TIP]
> **Windows 用户**：可直接将 `project_sync_hook.py` 放到 `%USERPROFILE%\.gemini\config\scripts\project-sync-hook.py`，并在 `%USERPROFILE%\.gemini\config\hooks.json` 中参考 [`hooks.example.json`](./hooks.example.json) 注册对应命令（将 `/usr/bin/python3` 替换为 `python`）。

---

## 常用命令行工具

```zsh
SCRIPT="$HOME/.gemini/config/scripts/project-sync-hook.py"

# 查看当前工作区已同步对话、活跃文件锁与可用备份数
python3 "$SCRIPT" status --dir "<工作区路径>"

# 输出面向多会话协同的全盘进度与目录体检只读快照
python3 "$SCRIPT" overview --dir "<工作区路径>"

# 列出最近修改前的自动后悔药备份
python3 "$SCRIPT" undo-list --dir "<工作区路径>"

# 恢复指定备份（恢复前会顺手备份当前现场，确保可逆）
python3 "$SCRIPT" restore --dir "<工作区路径>" --id "<备份ID>"

# 定稿收尾：清空当前项目的自动后悔药备份
python3 "$SCRIPT" clean-undo --dir "<工作区路径>"

# 创建里程碑快照到项目内 99-历史封版/
python3 "$SCRIPT" milestone --dir "<工作区路径>" --name "<版本说明>"

# 让某个目录跳过跨窗口同步（支持 mute / unmute / list-muted）
python3 "$SCRIPT" mute --dir "<目录路径>"
```

## 彻底卸载

```zsh
./uninstall.sh
```
