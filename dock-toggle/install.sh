#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
INSTALL_DIR="${INSTALL_DIR:-$HOME/Applications}"
APP_DIR="$INSTALL_DIR/DockToggle.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
BUNDLE_ID="com.local.docktoggle"
LABEL="com.local.docktoggle"
LAUNCH_AGENTS_DIR="$HOME/Library/LaunchAgents"
PLIST_PATH="$LAUNCH_AGENTS_DIR/$LABEL.plist"
LOG_PATH="$HOME/Library/Logs/DockToggle.log"

TMP_WORK_DIR="$(mktemp -d /tmp/DockToggleBuild.XXXXXX)"
trap 'rm -rf "$TMP_WORK_DIR"' EXIT
ICONSET_DIR="$TMP_WORK_DIR/AppIcon.iconset"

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
  "$SCRIPT_DIR/Sources/StatusWindowController.swift" \
  "$SCRIPT_DIR/Sources/main.swift" \
  -o "$MACOS_DIR/DockToggle"

echo "4) 动态生成应用图标 AppIcon.icns..."
mkdir -p "$ICONSET_DIR"
swift - "$ICONSET_DIR" << 'EOF'
import Cocoa

let outDir = CommandLine.arguments[1]
let sizes: [(String, CGFloat)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

for (filename, size) in sizes {
    let img = NSImage(size: NSSize(width: size, height: size))
    img.lockFocus()
    let rect = NSRect(x: 0, y: 0, width: size, height: size)
    let inset = size * 0.09
    let bgRect = rect.insetBy(dx: inset, dy: inset)
    let path = NSBezierPath(roundedRect: bgRect, xRadius: size * 0.225, yRadius: size * 0.225)
    let grad = NSGradient(colors: [
        NSColor(srgbRed: 0.24, green: 0.56, blue: 0.98, alpha: 1.0),
        NSColor(srgbRed: 0.36, green: 0.32, blue: 0.92, alpha: 1.0)
    ])
    grad?.draw(in: path, angle: -90)

    if let sym = NSImage(systemSymbolName: "dock.rectangle", accessibilityDescription: nil) {
        let cfg = NSImage.SymbolConfiguration(pointSize: size * 0.44, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
        let styled = sym.withSymbolConfiguration(cfg) ?? sym
        let s = styled.size
        styled.draw(in: NSRect(x: (size - s.width) / 2, y: (size - s.height) / 2, width: s.width, height: s.height))
    }
    img.unlockFocus()
    if let tiff = img.tiffRepresentation,
       let rep = NSBitmapImageRep(data: tiff),
       let png = rep.representation(using: .png, properties: [:]) {
        try? png.write(to: URL(fileURLWithPath: "\(outDir)/\(filename)"))
    }
}
EOF

if command -v iconutil >/dev/null 2>&1; then
  iconutil -c icns "$ICONSET_DIR" -o "$RESOURCES_DIR/AppIcon.icns" || true
fi

echo "5) 写入 Info.plist..."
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
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.local.docktoggle</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>DockToggle</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.1.0</string>
    <key>CFBundleVersion</key>
    <string>2</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST

echo "6) 对应用进行签名..."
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

echo "7) 写入并加载 LaunchAgent 静默开机自启..."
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
        <string>--background</string>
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
echo "ℹ️ 平时后台静默运行；双击 $APP_DIR 可随时唤起状态控制面板。"
