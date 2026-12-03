import AppKit
import CoreGraphics
import Foundation

// 生成 macOS 1024x1024 连续圆角（Squircle 风格）图标与全套 iconset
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

    // 统一在 1024x1024 逻辑坐标系下绘制，再缩放至目标像素尺寸
    let scale = s / 1024.0
    cg.scaleBy(x: scale, y: scale)

    // macOS 标准圆角矩形区域（居中 824x824，圆角约 185）
    let cardRect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let cardRadius: CGFloat = 185
    let cardPath = CGPath(roundedRect: cardRect, cornerWidth: cardRadius, cornerHeight: cardRadius, transform: nil)

    // 1. 卡片外部柔和投影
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

    // 2. 卡片渐变背景（苹果电池活力绿）
    cg.saveGState()
    cg.addPath(cardPath)
    cg.clip()

    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let gradColors = [
        NSColor(calibratedRed: 0.27, green: 0.90, blue: 0.47, alpha: 1.0).cgColor, // 顶部亮翡翠绿
        NSColor(calibratedRed: 0.16, green: 0.78, blue: 0.36, alpha: 1.0).cgColor, // 中部苹果绿
        NSColor(calibratedRed: 0.08, green: 0.58, blue: 0.26, alpha: 1.0).cgColor  // 底部深翠绿
    ] as CFArray
    let grad = CGGradient(colorsSpace: colorSpace, colors: gradColors, locations: [0.0, 0.5, 1.0])!
    cg.drawLinearGradient(
        grad,
        start: CGPoint(x: 512, y: 924),
        end: CGPoint(x: 512, y: 100),
        options: []
    )

    // 顶部柔和环境高光（增添玻璃立体质感，startRadius 必须为 0 避免中心出现圆洞）
    let glowColors = [
        NSColor(calibratedWhite: 1.0, alpha: 0.24).cgColor,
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

    // 3. 卡片边缘精细内高光描边（在 clip 内绘制，边缘绝不溢出发灰）
    let borderPath = CGPath(roundedRect: cardRect.insetBy(dx: 2, dy: 2), cornerWidth: cardRadius - 2, cornerHeight: cardRadius - 2, transform: nil)
    cg.addPath(borderPath)
    cg.setStrokeColor(NSColor(calibratedWhite: 1.0, alpha: 0.32).cgColor)
    cg.setLineWidth(4)
    cg.strokePath()
    cg.restoreGState()

    // 4. 电池主体（视觉整体居中，略左偏补偿右侧正极凸起）
    let bodyWidth: CGFloat = 468
    let bodyHeight: CGFloat = 258
    let bodyX: CGFloat = 512 - bodyWidth / 2 - 14
    let bodyY: CGFloat = 512 - bodyHeight / 2
    let bodyRect = CGRect(x: bodyX, y: bodyY, width: bodyWidth, height: bodyHeight)
    let bodyCorner: CGFloat = 54

    // 电池外框与正极触点投影
    let capWidth: CGFloat = 32
    let capHeight: CGFloat = 96
    let capRect = CGRect(x: bodyRect.maxX + 18, y: 512 - capHeight / 2, width: capWidth, height: capHeight)

    let outerPath = CGPath(roundedRect: bodyRect, cornerWidth: bodyCorner, cornerHeight: bodyCorner, transform: nil)
    let capPath = CGPath(roundedRect: capRect, cornerWidth: 16, cornerHeight: 16, transform: nil)

    // 绘制电池正极触点（半透亮白）
    cg.saveGState()
    cg.setShadow(
        offset: CGSize(width: 0, height: -8),
        blur: 16,
        color: NSColor(calibratedWhite: 0, alpha: 0.18).cgColor
    )
    cg.addPath(capPath)
    cg.setFillColor(NSColor(calibratedWhite: 1.0, alpha: 0.92).cgColor)
    cg.fillPath()
    cg.restoreGState()

    // 绘制电池外框（厚实纯白描边 + 内部半透背景）
    cg.saveGState()
    cg.setShadow(
        offset: CGSize(width: 0, height: -10),
        blur: 18,
        color: NSColor(calibratedWhite: 0, alpha: 0.20).cgColor
    )
    cg.addPath(outerPath)
    cg.setFillColor(NSColor(calibratedRed: 0.05, green: 0.44, blue: 0.19, alpha: 0.26).cgColor)
    cg.fillPath()
    cg.restoreGState()

    cg.saveGState()
    cg.addPath(outerPath)
    cg.setStrokeColor(NSColor(calibratedWhite: 1.0, alpha: 0.96).cgColor)
    cg.setLineWidth(26)
    cg.strokePath()
    cg.restoreGState()

    // 5. 内部满格电芯 + 闪电镂空效果
    let cellRect = bodyRect.insetBy(dx: 32, dy: 32)
    let cellPath = CGPath(roundedRect: cellRect, cornerWidth: 28, cornerHeight: 28, transform: nil)

    // 使用透明度图层实现电芯上的闪电精准镂空/填充
    cg.saveGState()
    cg.beginTransparencyLayer(auxiliaryInfo: nil)

    cg.addPath(cellPath)
    cg.setFillColor(NSColor(calibratedWhite: 1.0, alpha: 0.95).cgColor)
    cg.fillPath()

    // 闪电几何路径（居中在电池主体中心）
    let cx = bodyRect.midX
    let cy = bodyRect.midY
    func makeBoltPath(scale bScale: CGFloat) -> CGPath {
        // 标准锐利斜向闪电，y 向上为正（CG 坐标系）
        let pts: [(CGFloat, CGFloat)] = [
            (20, 108),
            (-64, -8),
            (-6, -8),
            (-24, -108),
            (66, 10),
            (6, 10)
        ]
        let p = CGMutablePath()
        for (i, pt) in pts.enumerated() {
            let x = cx + pt.0 * bScale
            let y = cy + pt.1 * bScale
            if i == 0 {
                p.move(to: CGPoint(x: x, y: y))
            } else {
                p.addLine(to: CGPoint(x: x, y: y))
            }
        }
        p.closeSubpath()
        return p
    }

    // 先在满电芯上用 clear 模式挖出带圆角缓冲的闪电隔离带，形成极具苹果辨识度的负空间
    let cutoutBolt = makeBoltPath(scale: 1.15)
    cg.saveGState()
    cg.setBlendMode(.clear)
    cg.addPath(cutoutBolt)
    cg.setLineJoin(.round)
    cg.setLineWidth(30)
    cg.strokePath()
    cg.addPath(cutoutBolt)
    cg.fillPath()
    cg.restoreGState()

    // 再在中心填回一枚明亮的阳光金黄闪电（100% 满电突击感）
    let innerBolt = makeBoltPath(scale: 1.08)
    cg.saveGState()
    cg.setShadow(
        offset: CGSize(width: 0, height: -5),
        blur: 10,
        color: NSColor(calibratedWhite: 0, alpha: 0.28).cgColor
    )
    cg.addPath(innerBolt)
    cg.setFillColor(NSColor(calibratedRed: 1.0, green: 0.85, blue: 0.12, alpha: 1.0).cgColor)
    cg.fillPath()
    cg.restoreGState()

    cg.endTransparencyLayer()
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
