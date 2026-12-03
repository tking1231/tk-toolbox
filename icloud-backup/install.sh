#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN_DIR="$HOME/.local/bin"
CONFIG_DIR="$HOME/.config/icloud-backup"
STATE_DIR="$HOME/.local/state/icloud-backup"
LAUNCH_AGENTS_DIR="$HOME/Library/LaunchAgents"
APPS_DIR="$HOME/Applications"

CORE_PY="$BIN_DIR/icloud_backup.py"
CLI_WRAPPER="$BIN_DIR/icloud-backup-now"
LAUNCH_WRAPPER="$BIN_DIR/launch_icloud_backup.sh"
SOURCES_CFG="$CONFIG_DIR/sources.txt"

LABEL="com.local.icloud-backup"
PLIST_PATH="$LAUNCH_AGENTS_DIR/$LABEL.plist"
QUICK_APP="$APPS_DIR/一键备份到iCloud.app"

BACKUP_HOUR="${BACKUP_HOUR:-12}"
BACKUP_MINUTE="${BACKUP_MINUTE:-0}"

echo "1) 创建所需目录..."
mkdir -p "$BIN_DIR" "$CONFIG_DIR" "$STATE_DIR" "$LAUNCH_AGENTS_DIR" "$APPS_DIR"

echo "2) 安装核心脚本与命令行快捷指令..."
cp "$SCRIPT_DIR/icloud_backup.py" "$CORE_PY"
chmod 755 "$CORE_PY"

cat > "$CLI_WRAPPER" <<EOF
#!/bin/zsh
# 一键立即单向备份指定目录到 iCloud 云盘
exec /usr/bin/python3 "$CORE_PY" --cooldown 5 --trigger manual "\$@"
EOF
chmod 755 "$CLI_WRAPPER"

cat > "$LAUNCH_WRAPPER" <<EOF
#!/bin/zsh
mkdir -p "$STATE_DIR"
echo "scheduled" > "$STATE_DIR/pending_mode"
/usr/bin/open -g -a "$QUICK_APP"
EOF
chmod 755 "$LAUNCH_WRAPPER"

echo "3) 初始化源目录清单 sources.txt（若已存在则保留）..."
if [[ ! -f "$SOURCES_CFG" ]]; then
  cp "$SCRIPT_DIR/sources.example.txt" "$SOURCES_CFG"
  echo "   已生成模板配置：$SOURCES_CFG"
else
  echo "   保留现有配置：$SOURCES_CFG"
fi

echo "4) 生成 Spotlight 快捷触发 App：$QUICK_APP ..."
rm -rf "$QUICK_APP"
TMP_SCPT="$(mktemp /tmp/icloud_backup_app.XXXXXX.applescript)"
trap 'rm -f "$TMP_SCPT"' EXIT
cat > "$TMP_SCPT" <<EOF
do shell script "/usr/bin/python3 \"$CORE_PY\" --cooldown 5 --trigger manual --consume-mode-file >/dev/null 2>&1"
EOF
osacompile -o "$QUICK_APP" "$TMP_SCPT"

echo "5) 写入并加载定时任务（每天 ${BACKUP_HOUR}:$(printf '%02d' "$BACKUP_MINUTE") 自动执行）..."
cat > "$PLIST_PATH" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$LABEL</string>

    <key>ProgramArguments</key>
    <array>
        <string>/bin/zsh</string>
        <string>$LAUNCH_WRAPPER</string>
    </array>

    <!-- 每天定时自动执行一次；若合盖休眠错过，下次唤醒自动补跑 -->
    <key>StartCalendarInterval</key>
    <dict>
        <key>Hour</key>
        <integer>$BACKUP_HOUR</integer>
        <key>Minute</key>
        <integer>$BACKUP_MINUTE</integer>
    </dict>

    <key>StandardOutPath</key>
    <string>$STATE_DIR/launchd.out.log</string>
    <key>StandardErrorPath</key>
    <string>$STATE_DIR/launchd.err.log</string>

    <key>ProcessType</key>
    <string>Background</string>
</dict>
</plist>
EOF

UID_NUM="$(id -u)"
launchctl bootout "gui/$UID_NUM/$LABEL" >/dev/null 2>&1 || true
launchctl bootstrap "gui/$UID_NUM" "$PLIST_PATH"

echo ""
echo "✅ 安装完成！下一步请先配置你要备份的本地目录："
echo "   1. 编辑：$SOURCES_CFG（每行填一个本地文件夹路径）"
echo "   2. 预演检查：\"$CLI_WRAPPER\" --dry-run"
echo "   3. 立即手动备份：\"$CLI_WRAPPER\"（或在 Spotlight 搜「一键备份到iCloud」）"
