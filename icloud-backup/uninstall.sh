#!/bin/zsh
set -euo pipefail

LABEL="com.local.icloud-backup"
PLIST_PATH="$HOME/Library/LaunchAgents/$LABEL.plist"
BIN_DIR="$HOME/.local/bin"
STATE_DIR="$HOME/.local/state/icloud-backup"
QUICK_APP="$HOME/Applications/一键备份到iCloud.app"

echo "正在停止并卸载 icloud-backup..."
launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true

rm -f "$PLIST_PATH"
rm -f "$BIN_DIR/icloud_backup.py" "$BIN_DIR/icloud-backup-now" "$BIN_DIR/launch_icloud_backup.sh"
rm -rf "$QUICK_APP"
rm -rf "$STATE_DIR"

echo "✅ icloud-backup 已卸载。"
echo "ℹ️ 你的配置文件 (~/.config/icloud-backup/sources.txt) 与 iCloud 云盘中的已有备份文件均已完整保留。"
