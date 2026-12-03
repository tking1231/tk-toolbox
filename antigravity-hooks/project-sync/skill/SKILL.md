---
name: project-ops
description: >-
  跨窗口协同、自动后悔药恢复与清理、里程碑封版与文件锁排查技能。当用户说“退回上一版 / 恢复自动备份 /
  定稿 / 收尾 / 清理中间文件 / 存个版本封版 / 查看同项目其他对话完整记录 / 关掉或排查跨窗口同步与文件锁”时加载。
---

# 项目协同与版本保底操作指引

本机全局 Hook（`project-sync-guard`）在后台静默运行，所有状态与自动备份均存放在 `~/Library/Application Support/agy-project-sync/`（纯本机、不占项目目录、不消耗模型额度）。

## 1. 常用 CLI 命令（零依赖，直接用 `run_command` 调用）

```bash
SCRIPT="$HOME/.gemini/config/scripts/project-sync-hook.py"

# 查看当前工作区已同步的各主对话、活跃文件锁与可用备份数
python3 "$SCRIPT" status --dir "<当前工作区路径>"

# 列出最近 20 条改前自动后悔药（可加 --file 过滤）
python3 "$SCRIPT" undo-list --dir "<当前工作区路径>"

# 恢复指定备份（恢复前会自动先备份当前现场，确保可逆）
python3 "$SCRIPT" restore --dir "<当前工作区路径>" --id "<备份ID>"

# 定稿收尾时一键清空当前项目的全部自动后悔药备份
python3 "$SCRIPT" clean-undo --dir "<当前工作区路径>"

# 将当前项目（或指定文件）存为一个正式里程碑快照到 99-历史封版/
python3 "$SCRIPT" milestone --dir "<当前工作区路径>" --name "<场景标签>"

# 仅在确认无其他窗口/进程写入时，清理残留文件锁
python3 "$SCRIPT" clear-locks --dir "<当前工作区路径>"

# 跳过指定目录本体的跨对话同步（不加 --recursive 时绝不影响其下嵌套的子项目目录）
python3 "$SCRIPT" mute --dir "<目录路径>"
python3 "$SCRIPT" unmute --dir "<目录路径>"
python3 "$SCRIPT" list-muted
```

## 2. 常见场景处理准则

1. **用户说「退回上一版 / 退回刚才那版」**：
   - 先运行 `undo-list` 找到对应文件的最近备份 ID，确认后执行 `restore` 恢复，告知已恢复到哪个时间点的版本，并说明当前现场也顺手留了备份。
2. **用户说「存个版本，叫 XXX」**：
   - 执行 `milestone --name "XXX"`，完成后告知封版存放路径（位于项目内 `99-历史封版/`）。
3. **用户追问隔壁对话的具体细节**：
   - 直接用 `read_file` 读取 `[同项目其他对话最新同步]` 提示里附带的 `transcript.jsonl` 路径（优先读末尾或关键词段落）后直接回答，不要让用户切窗口重传。
4. **写入被 WPS/Office 锁或跨窗口锁拦截时**：
   - 严禁绕过锁强行写文件；用简洁明了的提示告诉用户哪个文件正在被 WPS/Office 或隔壁哪个对话占用，请对方保存并关闭软件或稍等几秒再试。
5. **用户说「关掉跨窗口同步」或「重新开启」**：
   - 修改 `~/.gemini/config/hooks.json` 中 `"project-sync-guard"` 的 `"enabled"` 为 `false` 或 `true`，保持 `"keep-awake-while-running"` 原封不动。
6. **用户说「这个目录不用跨窗口同步 / 以后跳过 XX 目录 / 恢复 XX 目录同步」**：
   - 运行 `mute --dir "<目录路径>"`（默认不加 `--recursive`，仅跳过该目录本体；仅当用户明确说连下面子文件夹都不要时才加 `--recursive`）或 `unmute`，并明确说明“只跳过该目录本体，不影响里面嵌套的子项目”。
7. **用户说「定稿 / 收尾 / 清理中间文件 / 把过程备份删掉」**：
   - 运行 `clean-undo --dir "<当前工作区路径>"`，同时清理当前任务对应的临时缓存，并汇报共清理了多少份备份/过程文件、释放了多少空间。
