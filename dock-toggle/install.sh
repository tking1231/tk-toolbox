#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_DIR="$HOME/Applications/DockToggle.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
BUNDLE_ID="com.local.docktoggle"
LABEL="com.local.docktoggle"
LAUNCH_AGENTS_DIR="$HOME/Library/LaunchAgents"
PLIST_PATH="$LAUNCH_AGENTS_DIR/$LABEL.plist"
LOG_PATH="$HOME/Library/Logs/DockToggle.log"

echo "1) 终止旧的 DockToggle 进程（如有）..."
pkill -x DockToggle 2>/dev/null || true
sleep 0.3

echo "2) 创建应用目录结构：$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR" "$LAUNCH_AGENTS_DIR" "$HOME/Library/Logs"

echo "3) 编译 Swift 源码..."
swiftc -O -swift-version 5 \
  -framework Cocoa \
  -framework ApplicationServices \
  "$SCRIPT_DIR/Sources/DockClickManager.swift" \
  "$SCRIPT_DIR/Sources/main.swift" \
  -o "$MACOS_DIR/DockToggle"

echo "4) 写入 Info.plist..."
cat > "$CONTENTS_DIR/Info.plist" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>DockToggle</string>
    <key>CFBundleExecutable</key>
    <string>DockToggle</string>
    <key>CFBundleIdentifier</key>
    <string>com.local.docktoggle</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>DockToggle</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST

echo "5) 对应用进行签名..."
CERT_NAME="${CODESIGN_IDENTITY:-}"
if [[ -n "$CERT_NAME" ]] && security find-identity -v -p codesigning | grep -qF "$CERT_NAME"; then
  echo "   使用指定本地证书 ($CERT_NAME) 进行签名..."
  codesign --force --deep --sign "$CERT_NAME" --identifier "$BUNDLE_ID" "$APP_DIR"
else
  if [[ -n "$CERT_NAME" ]]; then
    echo "   ⚠️ 未找到指定证书 ($CERT_NAME)，回退至 Ad-hoc 签名..."
  fi
  codesign --force --deep --sign - --identifier "$BUNDLE_ID" "$APP_DIR"
fi

echo "6) 写入并加载 LaunchAgent 开机自启..."
cat > "$PLIST_PATH" << PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>AssociatedBundleIdentifiers</key>
    <string>$BUNDLE_ID</string>
    <key>KeepAlive</key>
    <dict>
        <key>SuccessfulExit</key>
        <false/>
    </dict>
    <key>Label</key>
    <string>$LABEL</string>
    <key>LimitLoadToSessionType</key>
    <string>Aqua</string>
    <key>ProcessType</key>
    <string>Interactive</string>
    <key>ProgramArguments</key>
    <array>
        <string>$MACOS_DIR/DockToggle</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>StandardErrorPath</key>
    <string>$LOG_PATH</string>
    <key>StandardOutPath</key>
    <string>$LOG_PATH</string>
</dict>
</plist>
PLIST

UID_NUM="$(id -u)"
launchctl bootout "gui/$UID_NUM/$LABEL" 2>/dev/null || true
sleep 0.3
launchctl bootstrap "gui/$UID_NUM" "$PLIST_PATH"

echo "✅ 安装完成！请确保在「系统设置 → 隐私与安全性 → 辅助功能（或设备控制和数据访问）」中允许 DockToggle。"
