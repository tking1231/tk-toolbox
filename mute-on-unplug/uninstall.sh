#!/bin/zsh
set -euo pipefail

label="com.local.MuteOnUnplug"
agent_file="$HOME/Library/LaunchAgents/$label.plist"
app_dir="$HOME/Library/Application Support/MuteOnUnplug"
log_file="$HOME/Library/Logs/MuteOnUnplug.log"

echo "正在停止并卸载 MuteOnUnplug..."
/bin/launchctl bootout "gui/$UID/$label" 2>/dev/null || true
pkill -x MuteOnUnplug 2>/dev/null || true
rm -f "$agent_file"
rm -rf "$app_dir"
rm -f "$log_file"

echo "✅ MuteOnUnplug 已彻底卸载。"
