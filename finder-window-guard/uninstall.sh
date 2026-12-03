#!/bin/zsh
set -euo pipefail

LABEL="com.local.FinderWindowGuard"
LAUNCH_PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
SUPPORT_DIR="$HOME/Library/Application Support/FinderWindowGuard"
QUICK_APP_DIR="$HOME/Applications/重置访达窗口.app"
LOG_PATH="$HOME/Library/Logs/FinderWindowGuard.log"

echo "正在停止并卸载 FinderWindowGuard..."
launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
pkill -x FinderWindowGuard >/dev/null 2>&1 || true

rm -f "$LAUNCH_PLIST"
rm -rf "$SUPPORT_DIR"
rm -rf "$QUICK_APP_DIR"
rm -f "$LOG_PATH"

echo "✅ FinderWindowGuard 已彻底卸载。"
