#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC_SWIFT="$SCRIPT_DIR/ChargeLimitDaemon.swift"
ICON_SWIFT="$SCRIPT_DIR/generate_icon.swift"

SUPPORT_DIR="$HOME/Library/Application Support/ChargeLimitDaemon"
BIN_PATH="$SUPPORT_DIR/ChargeLimitDaemon"
CONFIG_PATH="$SUPPORT_DIR/config.json"

LOG_DIR="$HOME/Library/Logs"
LOG_PATH="$LOG_DIR/ChargeLimitDaemon.log"

LAUNCH_AGENTS_DIR="$HOME/Library/LaunchAgents"
LABEL="com.local.ChargeLimitDaemon"
PLIST_PATH="$LAUNCH_AGENTS_DIR/$LABEL.plist"

BOOST_APP_DIR="$HOME/Applications/临时充满100%.app"
BOOST_MACOS_DIR="$BOOST_APP_DIR/Contents/MacOS"
BOOST_RESOURCES_DIR="$BOOST_APP_DIR/Contents/Resources"
BOOST_EXEC="$BOOST_MACOS_DIR/临时充满100%"
BOOST_PLIST="$BOOST_APP_DIR/Contents/Info.plist"
SHORTCUT_OUT="$SUPPORT_DIR/今日临时充满100%.shortcut"

TMP_WORK_DIR="$(mktemp -d /tmp/ChargeLimitDaemonBuild.XXXXXX)"
trap 'rm -rf "$TMP_WORK_DIR"' EXIT
ICON_ICNS="$TMP_WORK_DIR/AppIcon.icns"

echo "1) 准备目录..."
mkdir -p "$SUPPORT_DIR" "$LOG_DIR" "$LAUNCH_AGENTS_DIR" "$HOME/Applications"

echo "2) 编译 ChargeLimitDaemon 原生二进制..."
swiftc -O -whole-module-optimization "$SRC_SWIFT" -o "$BIN_PATH"
chmod 755 "$BIN_PATH"
codesign --force --sign - "$BIN_PATH" >/dev/null 2>&1 || true

echo "3) 初始化配置 config.json（若已存在则保留）..."
if [[ ! -f "$CONFIG_PATH" ]]; then
  cat > "$CONFIG_PATH" <<'EOF'
{
  "boostExpireHour" : 6,
  "leaveDebounceConnectedSeconds" : 15,
  "leaveDebounceDisconnectedSeconds" : 120,
  "notifyOnSwitch" : true,
  "officeRules" : {
    "displays" : [],
    "gateways" : []
  },
  "recheckAfterPowerConnectSeconds" : 5,
  "recheckAfterWakeSeconds" : 8,
  "shortcut100" : "充电至100%",
  "shortcut80" : "充电上限80%"
}
EOF
  echo "   已写入默认空白规则 config.json（请稍后用 --env 探测并填入你的显示器或网关规则）"
else
  echo "   保留现有 config.json"
fi

echo "4) 生成 Spotlight 启动器：$BOOST_APP_DIR ..."
rm -rf "$BOOST_APP_DIR"
mkdir -p "$BOOST_MACOS_DIR" "$BOOST_RESOURCES_DIR"

if [[ -f "$ICON_SWIFT" ]]; then
  TMP_ICONSET_DIR="$TMP_WORK_DIR/AppIcon.iconset"
  swift "$ICON_SWIFT" "$TMP_ICONSET_DIR"
  iconutil -c icns "$TMP_ICONSET_DIR" -o "$ICON_ICNS"
fi
if [[ -f "$ICON_ICNS" ]]; then
  cp "$ICON_ICNS" "$BOOST_RESOURCES_DIR/AppIcon.icns"
fi

TMP_LAUNCHER_SWIFT="$TMP_WORK_DIR/boost_launcher.swift"
cat > "$TMP_LAUNCHER_SWIFT" <<EOF
import Darwin

let bin = "$BIN_PATH"
let cBin = strdup(bin)
let cArg1 = strdup("--boost-toggle")
let cArg2 = strdup("--ui")
var argv: [UnsafeMutablePointer<CChar>?] = [cBin, cArg1, cArg2, nil]
execv(bin, &argv)
perror("execv")
exit(1)
EOF

swiftc -O "$TMP_LAUNCHER_SWIFT" -o "$BOOST_EXEC"
chmod 755 "$BOOST_EXEC"

cat > "$BOOST_PLIST" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>zh_CN</string>
  <key>CFBundleDisplayName</key>
  <string>临时充满100%</string>
  <key>CFBundleExecutable</key>
  <string>临时充满100%</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>com.local.ChargeLimitBoostApp</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>临时充满100%</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSApplicationCategoryType</key>
  <string>public.app-category.utilities</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
</dict>
</plist>
EOF

codesign --force --deep --sign - "$BOOST_APP_DIR" >/dev/null 2>&1 || true
touch "$BOOST_APP_DIR"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$BOOST_APP_DIR" >/dev/null 2>&1 || true
mdimport "$BOOST_APP_DIR" >/dev/null 2>&1 || true

echo "5) 生成备用签名快捷指令：$SHORTCUT_OUT ..."
TMP_UNSIGNED_SHORTCUT="$TMP_WORK_DIR/boost_shortcut.shortcut"
/usr/bin/python3 - "$TMP_UNSIGNED_SHORTCUT" "$BIN_PATH" <<'PYEOF'
import plistlib, sys, uuid

out_path, bin_path = sys.argv[1], sys.argv[2]
wf = {
    "WFWorkflowMinimumClientVersionString": "900",
    "WFWorkflowMinimumClientVersion": 900,
    "WFWorkflowIcon": {
        "WFWorkflowIconStartColor": 463140863,
        "WFWorkflowIconGlyphNumber": 59746,
    },
    "WFWorkflowClientVersion": "2605.0.5",
    "WFWorkflowOutputContentItemClasses": [],
    "WFWorkflowHasOutputFallback": False,
    "WFWorkflowActions": [
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.runshellscript",
            "WFWorkflowActionParameters": {
                "Script": f'"{bin_path}" --boost-toggle --ui',
                "Shell": "/bin/zsh",
                "UUID": str(uuid.uuid4()).upper(),
            },
        }
    ],
    "WFWorkflowInputContentItemClasses": [
        "WFAppStoreAppContentItem",
        "WFArticleContentItem",
        "WFContactContentItem",
        "WFDateContentItem",
        "WFEmailAddressContentItem",
        "WFGenericFileContentItem",
        "WFImageContentItem",
        "WFiTunesProductContentItem",
        "WFLocationContentItem",
        "WFDCMapsLinkContentItem",
        "WFAVAssetContentItem",
        "WFPDFContentItem",
        "WFPhoneNumberContentItem",
        "WFRichTextContentItem",
        "WFSafariWebPageContentItem",
        "WFStringContentItem",
        "WFURLContentItem",
    ],
    "WFWorkflowTypes": ["NCWidget", "WatchKit"],
}
with open(out_path, "wb") as f:
    plistlib.dump(wf, f, fmt=plistlib.FMT_BINARY)
PYEOF

if /usr/bin/shortcuts sign --mode anyone --input "$TMP_UNSIGNED_SHORTCUT" --output "$SHORTCUT_OUT" >/dev/null 2>&1; then
  echo "   已生成备用签名快捷指令：$SHORTCUT_OUT"
else
  cp "$TMP_UNSIGNED_SHORTCUT" "$SHORTCUT_OUT"
  echo "   已生成备用快捷指令（未签名）：$SHORTCUT_OUT"
fi

echo "6) 写入 LaunchAgent：$PLIST_PATH ..."
cat > "$PLIST_PATH" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$BIN_PATH</string>
    <string>--daemon</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ProcessType</key>
  <string>Background</string>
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

echo "7) 加载并启动后台守护进程..."
UID_NUM="$(id -u)"
launchctl bootout "gui/$UID_NUM/$LABEL" >/dev/null 2>&1 || true
sleep 0.5
launchctl bootstrap "gui/$UID_NUM" "$PLIST_PATH"

echo ""
echo "✅ 安装完成！请继续完成以下两步初始化配置："
echo "  1. 在系统「快捷指令」App 中新建两条快捷指令：『充电上限80%』和『充电至100%』（见 README.md）"
echo "  2. 在公司/固定工位连好显示器或 Wi-Fi 后运行下述命令查看硬件特征，并填入 $CONFIG_PATH："
echo "     \"$BIN_PATH\" --env"
