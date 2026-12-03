#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN_DIR="$HOME/.local/bin"
CONFIG_DIR="$HOME/.config/app-hotkey"
STATE_DIR="$HOME/.local/state/app-hotkey"
LAUNCH_AGENTS_DIR="$HOME/Library/LaunchAgents"

TARGET_PY="$BIN_DIR/app_hotkey.py"
CONFIG_FILE="$CONFIG_DIR/config.json"
LABEL="com.local.app-hotkey"
PLIST_PATH="$LAUNCH_AGENTS_DIR/$LABEL.plist"

echo "1) 准备目录..."
mkdir -p "$BIN_DIR" "$CONFIG_DIR" "$STATE_DIR" "$LAUNCH_AGENTS_DIR"

echo "2) 安装核心脚本：$TARGET_PY ..."
cp "$SCRIPT_DIR/app_hotkey.py" "$TARGET_PY"
chmod 755 "$TARGET_PY"

echo "3) 初始化配置：$CONFIG_FILE（若已存在则保留）..."
if [[ ! -f "$CONFIG_FILE" ]]; then
  cp "$SCRIPT_DIR/config.example.json" "$CONFIG_FILE"
  echo "   已写入默认配置（⌥ + Space 呼出 Reminders）"
else
  echo "   保留现有配置"
fi

echo "4) 写入并加载 LaunchAgent：$PLIST_PATH ..."
cat > "$PLIST_PATH" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>/usr/bin/python3</string>
        <string>$TARGET_PY</string>
        <string>--config</string>
        <string>$CONFIG_FILE</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>ThrottleInterval</key>
    <integer>30</integer>
    <key>LimitLoadToSessionType</key>
    <string>Aqua</string>
    <key>StandardOutPath</key>
    <string>$STATE_DIR/hotkey.log</string>
    <key>StandardErrorPath</key>
    <string>$STATE_DIR/hotkey.err</string>
</dict>
</plist>
EOF

UID_NUM="$(id -u)"
launchctl bootout "gui/$UID_NUM/$LABEL" >/dev/null 2>&1 || true
launchctl bootstrap "gui/$UID_NUM" "$PLIST_PATH"

echo ""
echo "✅ 安装完成！现在可以按 ⌥ + Space 呼出提醒事项（Reminders）。"
echo "ℹ️ 如需更换目标 App 或快捷键，请编辑 $CONFIG_FILE 后重启 LaunchAgent（详见 README.md）。"
