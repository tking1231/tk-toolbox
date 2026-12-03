#!/bin/zsh
set -euo pipefail

project_dir="${0:A:h}"
app_dir="$HOME/Library/Application Support/MuteOnUnplug"
agent_dir="$HOME/Library/LaunchAgents"
logs_dir="$HOME/Library/Logs"
agent_file="$agent_dir/com.local.MuteOnUnplug.plist"
binary="$app_dir/MuteOnUnplug"
label="com.local.MuteOnUnplug"

echo "1) 本地编译 MuteOnUnplug..."
"$project_dir/build.sh"

echo "2) 安装二进制与 LaunchAgent..."
mkdir -p "$app_dir" "$agent_dir" "$logs_dir"
cp "$project_dir/build/MuteOnUnplug" "$binary"

escaped_binary=${binary//&/&amp;}
escaped_binary=${escaped_binary//</&lt;}
escaped_binary=${escaped_binary//>/&gt;}
escaped_log=${logs_dir//&/&amp;}
escaped_log=${escaped_log//</&lt;}
escaped_log=${escaped_log//>/&gt;}

cat > "$agent_file" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$label</string>
  <key>ProgramArguments</key>
  <array>
    <string>$escaped_binary</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ProcessType</key>
  <string>Interactive</string>
  <key>StandardOutPath</key>
  <string>$escaped_log/MuteOnUnplug.log</string>
  <key>StandardErrorPath</key>
  <string>$escaped_log/MuteOnUnplug.log</string>
</dict>
</plist>
PLIST

/usr/bin/plutil -lint "$agent_file"
/bin/launchctl bootout "gui/$UID/$label" 2>/dev/null || true
/bin/launchctl bootstrap "gui/$UID" "$agent_file"

echo "✅ 安装完成！MuteOnUnplug 已在后台运行并设置为登录后自动启动。"
