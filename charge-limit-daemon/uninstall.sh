#!/bin/zsh
set -euo pipefail

LABEL="com.local.ChargeLimitDaemon"
PLIST_PATH="$HOME/Library/LaunchAgents/$LABEL.plist"
SUPPORT_DIR="$HOME/Library/Application Support/ChargeLimitDaemon"
BOOST_APP_DIR="$HOME/Applications/临时充满100%.app"
LOG_PATH="$HOME/Library/Logs/ChargeLimitDaemon.log"

echo "正在停止并卸载 ChargeLimitDaemon..."
launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
pkill -x ChargeLimitDaemon >/dev/null 2>&1 || true

rm -f "$PLIST_PATH"
rm -rf "$SUPPORT_DIR"
rm -rf "$BOOST_APP_DIR"
rm -f "$LOG_PATH"

if [[ -d "/Applications/临时充满100%.app" ]]; then
  echo "ℹ️ 检测到旧版位于 /Applications/临时充满100%.app，如需移除请手动删除。"
fi

echo "✅ ChargeLimitDaemon 已彻底卸载。"
