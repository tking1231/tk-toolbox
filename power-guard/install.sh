#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="PowerGuard"
BUNDLE_ID="com.local.PowerGuard"
LABEL="com.local.PowerGuard"
INSTALL_DIR="${INSTALL_DIR:-$HOME/Applications}"
APP_BUNDLE="$INSTALL_DIR/$APP_NAME.app"
LAUNCH_AGENTS_DIR="$HOME/Library/LaunchAgents"
PLIST_PATH="$LAUNCH_AGENTS_DIR/$LABEL.plist"

TMP_WORK_DIR="$(mktemp -d /tmp/PowerGuardBuild.XXXXXX)"
trap 'rm -rf "$TMP_WORK_DIR"' EXIT
ICONSET_DIR="$TMP_WORK_DIR/AppIcon.iconset"
SCRATCH_DIR="$TMP_WORK_DIR/build"

echo "1) 编译 Release 版本 $APP_NAME（产物放在临时目录，不污染源码目录）..."
cd "$SCRIPT_DIR"
swift build -c release --scratch-path "$SCRATCH_DIR"

BIN_PATH="$SCRATCH_DIR/release/$APP_NAME"
if [[ ! -x "$BIN_PATH" ]]; then
  echo "❌ 未找到编译产物：$BIN_PATH"
  exit 1
fi

echo "2) 生成应用图标 AppIconBright.icns..."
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
    let radius = size * 0.225
    let path = NSBezierPath(roundedRect: bgRect, xRadius: radius, yRadius: radius)

    let grad = NSGradient(colors: [
        NSColor(srgbRed: 0.16, green: 0.78, blue: 0.86, alpha: 1.0),
        NSColor(srgbRed: 0.15, green: 0.52, blue: 0.96, alpha: 1.0)
    ])
    grad?.draw(in: path, angle: -90)

    NSGraphicsContext.saveGraphicsState()
    path.addClip()
    let glow = NSGradient(colors: [
        NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.28),
        NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.0)
    ])
    glow?.draw(
        fromCenter: NSPoint(x: size * 0.5, y: size * 0.86),
        radius: 0,
        toCenter: NSPoint(x: size * 0.5, y: size * 0.78),
        radius: size * 0.55,
        options: []
    )
    NSGraphicsContext.restoreGraphicsState()

    NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.25).setStroke()
    path.lineWidth = max(1.0, size * 0.012)
    path.stroke()

    if let sym = NSImage(systemSymbolName: "bolt.shield.fill", accessibilityDescription: nil) {
        let sizeCfg = NSImage.SymbolConfiguration(pointSize: size * 0.48, weight: .semibold)
        let colorCfg = NSImage.SymbolConfiguration(paletteColors: [
            NSColor(srgbRed: 1.0, green: 0.80, blue: 0.16, alpha: 1.0),
            NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.98)
        ])
        let styled = sym.withSymbolConfiguration(sizeCfg.applying(colorCfg)) ?? sym
        let targetSize = styled.size
        let drawRect = NSRect(
            x: (size - targetSize.width) / 2,
            y: (size - targetSize.height) / 2,
            width: targetSize.width,
            height: targetSize.height
        )

        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor(srgbRed: 0.04, green: 0.18, blue: 0.42, alpha: 0.28)
        shadow.shadowOffset = NSSize(width: 0, height: -size * 0.02)
        shadow.shadowBlurRadius = size * 0.05
        shadow.set()
        styled.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
        NSGraphicsContext.restoreGraphicsState()
    }

    img.unlockFocus()

    if let tiff = img.tiffRepresentation,
       let rep = NSBitmapImageRep(data: tiff),
       let png = rep.representation(using: .png, properties: [:]) {
        try? png.write(to: URL(fileURLWithPath: "\(outDir)/\(filename)"))
    }
}
EOF

echo "3) 停止旧进程并组装 $APP_BUNDLE ..."
pkill -x "$APP_NAME" 2>/dev/null || true
sleep 0.3

mkdir -p "$INSTALL_DIR" "$LAUNCH_AGENTS_DIR"
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
chmod 755 "$APP_BUNDLE/Contents/MacOS/$APP_NAME"

if command -v iconutil >/dev/null 2>&1; then
  iconutil -c icns "$ICONSET_DIR" -o "$APP_BUNDLE/Contents/Resources/AppIconBright.icns" || true
fi

cat > "$APP_BUNDLE/Contents/Info.plist" << PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>$APP_NAME</string>
    <key>CFBundleDisplayName</key>
    <string>$APP_NAME</string>
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_ID</string>
    <key>CFBundleVersion</key>
    <string>2</string>
    <key>CFBundleShortVersionString</key>
    <string>1.1.0</string>
    <key>CFBundleExecutable</key>
    <string>$APP_NAME</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleIconFile</key>
    <string>AppIconBright</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST

echo "4) 本地签名..."
codesign --force --deep --sign - --identifier "$BUNDLE_ID" "$APP_BUNDLE" >/dev/null 2>&1 || true

echo "5) 注册开机自启并启动 $APP_NAME ..."
cat > "$PLIST_PATH" << PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>$APP_BUNDLE/Contents/MacOS/$APP_NAME</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <false/>
    <key>ProcessType</key>
    <string>Interactive</string>
</dict>
</plist>
PLIST

UID_NUM="$(id -u)"
launchctl bootout "gui/$UID_NUM/$LABEL" >/dev/null 2>&1 || true
launchctl bootstrap "gui/$UID_NUM" "$PLIST_PATH"

echo "✅ 安装完成！PowerGuard 已出现在顶部菜单栏并开启开机自启（可在应用设置页随时关闭自启）。"
