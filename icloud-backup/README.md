# icloud-backup（macOS 本地目录单向安全备份到 iCloud）

把本地重要目录（如 `~/Documents/xxx`）**单向干净备份**到 iCloud 云盘，兼顾本地磁盘省空间与防误删后悔药。

## 为什么不用直接把工作目录放进 iCloud 云盘？

直接把活跃工作目录扔进 iCloud，经常遇到：`node_modules` / `.venv` 上万小文件把云同步卡死、旧文件被静默释放（dataless）导致脚本读不到、或者误删文件直接双端同步销毁。

`icloud-backup` 专门解决这些问题：

- **严格单向只读扫描**：绝不反向修改、删除或覆盖你的本地源文件。
- **静默冷静期**：定时备份默认跳过 `180` 秒内刚改过的文件（手动触发默认 `5` 秒），避免还在写到一半的文件上云。
- **自动过滤垃圾**：跳过 `node_modules`、`.venv`、`__pycache__`、`.git`、`~$*`（Office 临时锁文件）、`*.tmp`、`.DS_Store` 等冗余内容。
- **零回下比对**：仅读取元数据（文件大小 + 修改时间 `2s` 容差），绝不触发已经优化释放的云端 dataless 占位文件重新下载。
- **30 天历史后悔药**：本地改版或删除的文件，不会直接在云端销毁，而是自动转存到云盘备份目录下的 `_历史归档/YYYY-MM-DD/` 保留 `30` 天。
- **自动释放云端本地占位**：新文件上传留存满 `10` 分钟后自动调用 `brctl evict` 释放本地空间（macOS FileProvider 会强制保护未传完的文件，确保安全），避免云盘备份在本地双倍占空间。

---

## 一键安装

```zsh
cd icloud-backup
chmod +x install.sh uninstall.sh
./install.sh
```

> [!TIP]
> 默认每天 **12:00** 自动备份一次（若当时电脑合盖休眠，下次唤醒时会自动补跑）。如果希望换时间，可以在安装时传环境变量：`BACKUP_HOUR=20 BACKUP_MINUTE=30 ./install.sh`。

---

## 首次配置与日常使用

1. **编辑需要备份的目录清单**：
   打开 `~/.config/icloud-backup/sources.txt`（参考 [`sources.example.txt`](./sources.example.txt)），每行写一个本地目录路径：
   ```text
   ~/Documents/重要项目
   ~/Documents/学习资料
   ```
2. **预演检查（强烈建议首次跑一遍，不实际写文件）**：
   ```zsh
   ~/.local/bin/icloud-backup-now --dry-run
   ```
3. **立即手动备份**：
   - 在终端运行：`~/.local/bin/icloud-backup-now`
   - 或按下 `Cmd + Space` 在 Spotlight 搜索 **`一键备份到iCloud`** 并回车（首次访问受保护目录时请按系统弹窗点击 **允许**）。
4. **自定义 iCloud 目标文件夹名称（可选）**：
   默认备份到 `~/Library/Mobile Documents/com~apple~CloudDocs/MacBackup`。如需更改，可设置环境变量 `ICLOUD_BACKUP_ROOT` 或传入 `--backup-root <路径>`。

---

## 常用参数与日志查看

```zsh
# 查看所有命令行参数
/usr/bin/python3 ~/.local/bin/icloud_backup.py --help

# 查看最近备份日志
tail -n 50 ~/.local/state/icloud-backup/backup.log
```

## 彻底卸载

```zsh
./uninstall.sh
```

> 卸载仅移除后台定时任务、脚本与快捷入口 App，不会删掉 `~/.config/icloud-backup/sources.txt` 和你 iCloud 云盘里已备份的文件。
