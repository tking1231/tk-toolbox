#!/bin/zsh
set -euo pipefail

LABEL="com.local.app-hotkey"
PLIST_PATH="$HOME/Library/LaunchAgents/$LABEL.plist"
TARGET_PY="$HOME/.local/bin/app_hotkey.py"
STATE_DIR="$HOME/.local/state/app-hotkey"

echo "正在停止并卸载 app-hotkey..."
launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
rm -f "$PLIST_PATH"
rm -f "$TARGET_PY"
rm -rf "$STATE_DIR"

echo "✅ app-hotkey 已卸载。"
echo "ℹ️ 你的个人配置 ~/.config/app-hotkey/config.json 已保留（如需一并移除可手动删除）。"
