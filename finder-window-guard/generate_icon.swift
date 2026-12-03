import AppKit
import CoreGraphics
import Foundation

// 生成 macOS 1024x1024 连续圆角图标（Finder 蓝渐变背景 + 居中固定比例窗口框与定位准星）与全套 iconset
let args = CommandLine.arguments
let outIconsetDir = args.count > 1 ? args[1] : "/tmp/AppIcon.iconset"

let fm = FileManager.default
try? fm.removeItem(atPath: outIconsetDir)
try fm.createDirectory(atPath: outIconsetDir, withIntermediateDirectories: true)

func drawIcon(size: Int) -> NSBitmapImageRep {
    let s = CGFloat(size)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: size,
        pixelsHigh: size,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    rep.size = NSSize(width: s, height: s)

    NSGraphicsContext.saveGraphicsState()
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = ctx
    let cg = ctx.cgContext

    cg.setAllowsAntialiasing(true)
    cg.setShouldAntialias(true)
    cg.interpolationQuality = .high

    let scale = s / 1024.0
    cg.scaleBy(x: scale, y: scale)

    // macOS 标准圆角矩形卡片（居中 824x824，圆角 185）
    let cardRect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let cardRadius: CGFloat = 185
    let cardPath = CGPath(roundedRect: cardRect, cornerWidth: cardRadius, cornerHeight: cardRadius, transform: nil)

    // 1. 卡片投影
    cg.saveGState()
    cg.setShadow(
        offset: CGSize(width: 0, height: -18),
        blur: 32,
        color: NSColor(calibratedWhite: 0, alpha: 0.28).cgColor
    )
    cg.addPath(cardPath)
    cg.setFillColor(NSColor.black.cgColor)
    cg.fillPath()
    cg.restoreGState()

    // 2. 清爽 Finder 渐变蓝背景
    cg.saveGState()
    cg.addPath(cardPath)
    cg.clip()

    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let gradColors = [
        NSColor(calibratedRed: 0.24, green: 0.72, blue: 0.99, alpha: 1.0).cgColor,
        NSColor(calibratedRed: 0.11, green: 0.50, blue: 0.94, alpha: 1.0).cgColor,
        NSColor(calibratedRed: 0.06, green: 0.34, blue: 0.78, alpha: 1.0).cgColor
    ] as CFArray
    let grad = CGGradient(colorsSpace: colorSpace, colors: gradColors, locations: [0.0, 0.52, 1.0])!
    cg.drawLinearGradient(
        grad,
        start: CGPoint(x: 512, y: 924),
        end: CGPoint(x: 512, y: 100),
        options: []
    )

    // 顶部柔和环境光
    let glowColors = [
        NSColor(calibratedWhite: 1.0, alpha: 0.26).cgColor,
        NSColor(calibratedWhite: 1.0, alpha: 0.0).cgColor
    ] as CFArray
    let glow = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0.0, 1.0])!
    cg.drawRadialGradient(
        glow,
        startCenter: CGPoint(x: 512, y: 880),
        startRadius: 0,
        endCenter: CGPoint(x: 512, y: 880),
        endRadius: 560,
        options: [.drawsBeforeStartLocation]
    )

    // 卡片内高光边框
    let borderPath = CGPath(roundedRect: cardRect.insetBy(dx: 2, dy: 2), cornerWidth: cardRadius - 2, cornerHeight: cardRadius - 2, transform: nil)
    cg.addPath(borderPath)
    cg.setStrokeColor(NSColor(calibratedWhite: 1.0, alpha: 0.34).cgColor)
    cg.setLineWidth(4)
    cg.strokePath()

    // 3. 居中虚线参考网格线（象征屏幕边界居中基准）
    cg.saveGState()
    cg.setStrokeColor(NSColor(calibratedWhite: 1.0, alpha: 0.20).cgColor)
    cg.setLineWidth(4)
    cg.setLineDash(phase: 0, lengths: [16, 14])
    cg.move(to: CGPoint(x: 512, y: 170))
    cg.addLine(to: CGPoint(x: 512, y: 854))
    cg.move(to: CGPoint(x: 170, y: 512))
    cg.addLine(to: CGPoint(x: 854, y: 512))
    cg.strokePath()
    cg.restoreGState()

    // 4. 居中“2/3 比例”标准窗口卡片
    let winW: CGFloat = 520
    let winH: CGFloat = 356
    let winRect = CGRect(x: 512 - winW / 2, y: 512 - winH / 2, width: winW, height: winH)
    let winCorner: CGFloat = 40
    let winPath = CGPath(roundedRect: winRect, cornerWidth: winCorner, cornerHeight: winCorner, transform: nil)

    cg.saveGState()
    cg.setShadow(
        offset: CGSize(width: 0, height: -14),
        blur: 24,
        color: NSColor(calibratedWhite: 0, alpha: 0.30).cgColor
    )
    cg.addPath(winPath)
    cg.setFillColor(NSColor(calibratedWhite: 1.0, alpha: 0.94).cgColor)
    cg.fillPath()
    cg.restoreGState()

    // 窗口内部细节（侧边栏 + 顶部三色灯 + 列表行）
    cg.saveGState()
    cg.addPath(winPath)
    cg.clip()

    // 左侧半透浅蓝侧边栏
    let sidebarRect = CGRect(x: winRect.minX, y: winRect.minY, width: 132, height: winH)
    cg.setFillColor(NSColor(calibratedRed: 0.90, green: 0.94, blue: 0.99, alpha: 1.0).cgColor)
    cg.fill(sidebarRect)

    // 侧边栏分隔线
    cg.setFillColor(NSColor(calibratedRed: 0.78, green: 0.85, blue: 0.94, alpha: 1.0).cgColor)
    cg.fill(CGRect(x: sidebarRect.maxX, y: winRect.minY, width: 2, height: winH))

    // 顶部红黄绿三点（Cocoa 坐标系 y 在上方）
    let dotY = winRect.maxY - 36
    let dotColors: [NSColor] = [
        NSColor(calibratedRed: 1.0, green: 0.37, blue: 0.34, alpha: 1.0),
        NSColor(calibratedRed: 1.0, green: 0.74, blue: 0.18, alpha: 1.0),
        NSColor(calibratedRed: 0.16, green: 0.80, blue: 0.30, alpha: 1.0)
    ]
    for (idx, c) in dotColors.enumerated() {
        let cx = winRect.minX + 34 + CGFloat(idx) * 26
        cg.setFillColor(c.cgColor)
        cg.fillEllipse(in: CGRect(x: cx - 8, y: dotY - 8, width: 16, height: 16))
    }

    // 侧边栏项目条
    cg.setFillColor(NSColor(calibratedRed: 0.73, green: 0.82, blue: 0.94, alpha: 1.0).cgColor)
    for row in 0..<4 {
        let ry = winRect.maxY - 102 - CGFloat(row) * 48
        let rPath = CGPath(roundedRect: CGRect(x: winRect.minX + 26, y: ry, width: 80, height: 18), cornerWidth: 9, cornerHeight: 9, transform: nil)
        cg.addPath(rPath)
        cg.fillPath()
    }

    // 主区域列表行
    for row in 0..<4 {
        let ry = winRect.maxY - 110 - CGFloat(row) * 54
        let alpha: CGFloat = row == 0 ? 0.88 : 0.45
        cg.setFillColor(NSColor(calibratedRed: 0.13, green: 0.51, blue: 0.94, alpha: alpha).cgColor)
        let w: CGFloat = row % 2 == 0 ? 310 : 250
        let rPath = CGPath(roundedRect: CGRect(x: sidebarRect.maxX + 32, y: ry, width: w, height: 22), cornerWidth: 11, cornerHeight: 11, transform: nil)
        cg.addPath(rPath)
        cg.fillPath()
    }

    cg.restoreGState()

    // 5. 四角居中锁定准星角标（白色高亮直角折线）
    let bracketLen: CGFloat = 68
    let pad: CGFloat = 34
    let bLeft = winRect.minX - pad
    let bRight = winRect.maxX + pad
    let bBottom = winRect.minY - pad
    let bTop = winRect.maxY + pad

    cg.saveGState()
    cg.setShadow(
        offset: CGSize(width: 0, height: -4),
        blur: 10,
        color: NSColor(calibratedWhite: 0, alpha: 0.28).cgColor
    )
    cg.setStrokeColor(NSColor(calibratedWhite: 1.0, alpha: 0.96).cgColor)
    cg.setLineWidth(14)
    cg.setLineCap(.round)
    cg.setLineJoin(.round)

    // 左上
    cg.move(to: CGPoint(x: bLeft, y: bTop - bracketLen))
    cg.addLine(to: CGPoint(x: bLeft, y: bTop))
    cg.addLine(to: CGPoint(x: bLeft + bracketLen, y: bTop))
    // 右上
    cg.move(to: CGPoint(x: bRight - bracketLen, y: bTop))
    cg.addLine(to: CGPoint(x: bRight, y: bTop))
    cg.addLine(to: CGPoint(x: bRight, y: bTop - bracketLen))
    // 左下
    cg.move(to: CGPoint(x: bLeft, y: bBottom + bracketLen))
    cg.addLine(to: CGPoint(x: bLeft, y: bBottom))
    cg.addLine(to: CGPoint(x: bLeft + bracketLen, y: bBottom))
    // 右下
    cg.move(to: CGPoint(x: bRight - bracketLen, y: bBottom))
    cg.addLine(to: CGPoint(x: bRight, y: bBottom))
    cg.addLine(to: CGPoint(x: bRight, y: bBottom + bracketLen))

    cg.strokePath()
    cg.restoreGState()

    cg.restoreGState()

    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let targets: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

for (filename, px) in targets {
    let rep = drawIcon(size: px)
    guard let data = rep.representation(using: .png, properties: [:]) else {
        fatalError("PNG 生成失败: \(filename)")
    }
    let outURL = URL(fileURLWithPath: outIconsetDir).appendingPathComponent(filename)
    try data.write(to: outURL)
}

print("已生成全尺寸 iconset 到: \(outIconsetDir)")
