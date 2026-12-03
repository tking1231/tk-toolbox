#!/usr/bin/env bash
set -euo pipefail

LABEL="com.local.docktoggle"
PLIST_PATH="$HOME/Library/LaunchAgents/$LABEL.plist"
APP_DIR="$HOME/Applications/DockToggle.app"
LOG_PATH="$HOME/Library/Logs/DockToggle.log"

echo "正在停止并卸载 DockToggle..."
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
pkill -x DockToggle 2>/dev/null || true

rm -f "$PLIST_PATH"
rm -rf "$APP_DIR"
rm -f "$LOG_PATH"

echo "✅ DockToggle 已彻底卸载。"
