#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC_SWIFT="$SCRIPT_DIR/FinderWindowGuard.swift"
ICON_SWIFT="$SCRIPT_DIR/generate_icon.swift"

SUPPORT_DIR="$HOME/Library/Application Support/FinderWindowGuard"
APP_BUNDLE="$SUPPORT_DIR/FinderWindowGuard.app"
APP_MACOS_DIR="$APP_BUNDLE/Contents/MacOS"
APP_RESOURCES_DIR="$APP_BUNDLE/Contents/Resources"
APP_EXEC="$APP_MACOS_DIR/FinderWindowGuard"
APP_PLIST="$APP_BUNDLE/Contents/Info.plist"
BIN_LINK="$SUPPORT_DIR/FinderWindowGuard"
CONFIG_PATH="$SUPPORT_DIR/config.json"

LOG_DIR="$HOME/Library/Logs"
LOG_PATH="$LOG_DIR/FinderWindowGuard.log"

LAUNCH_AGENTS_DIR="$HOME/Library/LaunchAgents"
LABEL="com.local.FinderWindowGuard"
LAUNCH_PLIST="$LAUNCH_AGENTS_DIR/$LABEL.plist"

QUICK_APP_DIR="$HOME/Applications/重置访达窗口.app"
QUICK_MACOS_DIR="$QUICK_APP_DIR/Contents/MacOS"
QUICK_RESOURCES_DIR="$QUICK_APP_DIR/Contents/Resources"
QUICK_EXEC="$QUICK_MACOS_DIR/重置访达窗口"
QUICK_PLIST="$QUICK_APP_DIR/Contents/Info.plist"

TMP_WORK_DIR="$(mktemp -d /tmp/FinderWindowGuardBuild.XXXXXX)"
trap 'rm -rf "$TMP_WORK_DIR"' EXIT
ICON_ICNS="$TMP_WORK_DIR/AppIcon.icns"

echo "1) 准备目录..."
mkdir -p "$SUPPORT_DIR" "$LOG_DIR" "$LAUNCH_AGENTS_DIR" "$HOME/Applications"

echo "2) 生成应用图标 AppIcon.icns（在临时目录生成，不污染源码目录）..."
if [[ -f "$ICON_SWIFT" ]]; then
  TMP_ICONSET_DIR="$TMP_WORK_DIR/AppIcon.iconset"
  swift "$ICON_SWIFT" "$TMP_ICONSET_DIR"
  iconutil -c icns "$TMP_ICONSET_DIR" -o "$ICON_ICNS"
fi

echo "3) 编译并组装原生应用包：$APP_BUNDLE ..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_MACOS_DIR" "$APP_RESOURCES_DIR"

if [[ -f "$ICON_ICNS" ]]; then
  cp "$ICON_ICNS" "$APP_RESOURCES_DIR/AppIcon.icns"
fi

cat > "$APP_PLIST" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD Apple//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>zh_CN</string>
  <key>CFBundleDisplayName</key>
  <string>FinderWindowGuard</string>
  <key>CFBundleExecutable</key>
  <string>FinderWindowGuard</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>com.local.FinderWindowGuard</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>FinderWindowGuard</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSAppleEventsUsageDescription</key>
  <string>需要控制访达（Finder）窗口边界，以便在打开新访达窗口时自动保持固定屏幕比例与居中显示。</string>
</dict>
</plist>
EOF

swiftc -O -whole-module-optimization "$SRC_SWIFT" -o "$APP_EXEC"
chmod 755 "$APP_EXEC"
codesign --force --deep --sign - -i "$LABEL" "$APP_BUNDLE" >/dev/null 2>&1 || true
ln -sf "$APP_EXEC" "$BIN_LINK"

echo "4) 初始化配置 config.json（若已存在则保留）..."
if [[ ! -f "$CONFIG_PATH" ]]; then
  cat > "$CONFIG_PATH" <<'EOF'
{
  "cascadeOffset" : 0,
  "finderHeightRatio" : 0.8429,
  "finderWidthRatio" : 0.7292,
  "manageSaveOpenPanels" : true,
  "minHeight" : 580,
  "minWidth" : 900,
  "panelHeightRatio" : 0.80,
  "panelWidthRatio" : 0.70,
  "skipToolbarlessWindows" : true,
  "syncNavPanelDefaults" : true
}
EOF
  echo "   已写入默认 config.json"
else
  echo "   保留现有 config.json"
fi

echo "5) 同步全局与常用沙盒应用下载/保存面板尺寸..."
"$BIN_LINK" --sync-panels

PANEL_SIZE_STR="$("/usr/bin/python3" - "$BIN_LINK" <<'PYEOF'
import json, subprocess, sys
out = subprocess.check_output([sys.argv[1], "--status"]).decode("utf-8", "ignore")
data = json.loads(out)
active = data.get("activeScreenName")
screens = data.get("screens", [])
target = next((s for s in screens if s.get("name") == active), screens[0] if screens else None)
if target and "panelTargetSize" in target and len(target["panelTargetSize"]) == 2:
    w, h = target["panelTargetSize"]
    print(f"{{{w}, {h}}}")
else:
    print("{1475, 843}")
PYEOF
)"

SANDBOX_CONTAINER_PLISTS=(
  "$HOME/Library/Containers/com.tencent.xinWeChat/Data/Library/Preferences/com.tencent.xinWeChat.plist"
  "$HOME/Library/Containers/com.tencent.WeWorkMac/Data/Library/Preferences/com.tencent.WeWorkMac.plist"
  "$HOME/Library/Containers/com.tencent.qq/Data/Library/Preferences/com.tencent.qq.plist"
  "$HOME/Library/Containers/com.kingsoft.wpsoffice.mac/Data/Library/Preferences/com.kingsoft.wpsoffice.mac.plist"
)

for c_plist in "${SANDBOX_CONTAINER_PLISTS[@]}"; do
  if [[ -f "$c_plist" ]]; then
    defaults write "$c_plist" NSNavPanelExpandedStateForSaveMode -bool true || true
    defaults write "$c_plist" NSNavPanelExpandedStateForSaveMode2 -bool true || true
    defaults write "$c_plist" NSNavPanelExpandedSizeForSaveMode -string "$PANEL_SIZE_STR" || true
    defaults write "$c_plist" NSNavPanelExpandedSizeForOpenMode -string "$PANEL_SIZE_STR" || true
    defaults write "$c_plist" NSNavPanelExpandedSizeForSaveMode2 -string "$PANEL_SIZE_STR" || true
    defaults write "$c_plist" NSNavPanelExpandedSizeForOpenMode2 -string "$PANEL_SIZE_STR" || true
    echo "   已同步沙盒面板配置：$(basename "$c_plist") -> $PANEL_SIZE_STR"
  fi
done

echo "6) 生成 Spotlight 快捷工具：$QUICK_APP_DIR ..."
rm -rf "$QUICK_APP_DIR"
mkdir -p "$QUICK_MACOS_DIR" "$QUICK_RESOURCES_DIR"
if [[ -f "$ICON_ICNS" ]]; then
  cp "$ICON_ICNS" "$QUICK_RESOURCES_DIR/AppIcon.icns"
fi

TMP_QUICK_SWIFT="$TMP_WORK_DIR/fwg_quick_launcher.swift"
cat > "$TMP_QUICK_SWIFT" <<EOF
import Darwin

let bin = "$APP_EXEC"
let cBin = strdup(bin)
let cArg = strdup("--normalize-now")
var argv: [UnsafeMutablePointer<CChar>?] = [cBin, cArg, nil]
execv(bin, &argv)
perror("execv")
exit(1)
EOF

swiftc -O "$TMP_QUICK_SWIFT" -o "$QUICK_EXEC"
chmod 755 "$QUICK_EXEC"

cat > "$QUICK_PLIST" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>zh_CN</string>
  <key>CFBundleDisplayName</key>
  <string>重置访达窗口</string>
  <key>CFBundleExecutable</key>
  <string>重置访达窗口</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>com.local.FinderWindowGuard.NormalizeApp</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>重置访达窗口</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSAppleEventsUsageDescription</key>
  <string>需要通过后台守护服务将已打开的访达（Finder）窗口重置为固定比例并居中显示。</string>
</dict>
</plist>
EOF

codesign --force --deep --sign - -i "com.local.FinderWindowGuard.NormalizeApp" "$QUICK_APP_DIR" >/dev/null 2>&1 || true
touch "$QUICK_APP_DIR"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP_BUNDLE" "$QUICK_APP_DIR" >/dev/null 2>&1 || true
mdimport "$QUICK_APP_DIR" >/dev/null 2>&1 || true

echo "7) 写入 LaunchAgent：$LAUNCH_PLIST ..."
cat > "$LAUNCH_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>AssociatedBundleIdentifiers</key>
  <string>$LABEL</string>
  <key>Label</key>
  <string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$APP_EXEC</string>
    <string>--daemon</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ProcessType</key>
  <string>Interactive</string>
  <key>LimitLoadToSessionType</key>
  <string>Aqua</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key>
    <string>/usr/bin:/bin:/usr/sbin:/sbin</string>
  </dict>
  <key>StandardOutPath</key>
  <string>$LOG_PATH</string>
  <key>StandardErrorPath</key>
  <string>$LOG_PATH</string>
</dict>
</plist>
EOF

echo "8) 加载并启动后台守护进程..."
UID_NUM="$(id -u)"
launchctl bootout "gui/$UID_NUM/$LABEL" >/dev/null 2>&1 || true
sleep 0.5
launchctl bootstrap "gui/$UID_NUM" "$LAUNCH_PLIST"
sleep 0.8

echo "9) 若守护进程尚未获得辅助功能权限，触发自身弹窗注册..."
DAEMON_AX_OK="$("/usr/bin/python3" - "$SUPPORT_DIR/state.json" <<'PYEOF'
import json, sys
try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        print("true" if json.load(f).get("accessibilityTrusted") else "false")
except Exception:
    print("false")
PYEOF
)"
if [[ "$DAEMON_AX_OK" != "true" ]]; then
  "$BIN_LINK" --prompt-ax || true
fi

echo "10) 当前状态报告："
"$BIN_LINK" --status
echo "✅ 安装完成！"
