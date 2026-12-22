#!/usr/bin/env bash
set -euo pipefail

LABEL="com.local.PowerGuard"
PLIST_PATH="$HOME/Library/LaunchAgents/$LABEL.plist"
USER_APP="$HOME/Applications/PowerGuard.app"

echo "正在停止并卸载 PowerGuard..."
launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
pkill -x PowerGuard 2>/dev/null || true

rm -f "$PLIST_PATH"
rm -rf "$USER_APP"

if [[ -d "/Applications/PowerGuard.app" ]]; then
  echo "ℹ️ 检测到 /Applications/PowerGuard.app，如为本工具安装且需移除请手动删除。"
fi

echo "✅ PowerGuard 已卸载。"
