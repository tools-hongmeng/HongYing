// swift Icon.swift <path/to/HongYing.iconset>
// iconutil -c icns <path/to/HongYing.iconset> -o <path/to/HongYing.icns>
import AppKit

private func color(_ rgb: Int, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255,
            green: CGFloat((rgb >> 8) & 255) / 255,
            blue: CGFloat(rgb & 255) / 255, alpha: alpha)
}

private func rounded(_ rect: NSRect, _ radius: CGFloat) -> NSBezierPath {
    NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
}

private func gradient(_ path: NSBezierPath, _ colors: [NSColor], angle: CGFloat = -62) {
    NSGradient(colors: colors)!.draw(in: path, angle: angle)
}

private func clipped(to path: NSBezierPath, _ draw: () -> Void) {
    NSGraphicsContext.saveGraphicsState()
    path.addClip()
    draw()
    NSGraphicsContext.restoreGraphicsState()
}

private func glow(_ rgb: Int, at point: NSPoint, radius: CGFloat, alpha: CGFloat) {
    NSGradient(starting: color(rgb, alpha), ending: color(rgb, 0))!
        .draw(fromCenter: point, radius: 0, toCenter: point, radius: radius, options: [])
}

private func shadow(_ path: NSBezierPath, tint: Int, blur: CGFloat, dy: CGFloat, opacity: CGFloat) {
    NSGraphicsContext.saveGraphicsState()
    let context = NSGraphicsContext.current!.cgContext
    let scale = context.ctm.a
    context.setShadow(offset: CGSize(width: 0, height: dy * scale), blur: blur * scale,
                      color: color(tint, opacity).cgColor)
    color(0xFFFFFF).setFill()
    path.fill()
    NSGraphicsContext.restoreGraphicsState()
}

private func stroke(_ path: NSBezierPath, _ rgb: Int, _ opacity: CGFloat, width: CGFloat) {
    color(rgb, opacity).setStroke()
    path.lineWidth = width
    path.stroke()
}

// The blank margin is part of a macOS icon. Keep it even at every resolution.
private func tileShape() -> NSBezierPath {
    let path = NSBezierPath()
    path.move(to: NSPoint(x: 391, y: 100))
    for quarter in 0..<4 {
        var transform = AffineTransform()
        transform.translate(x: 512, y: 512)
        transform.rotate(byDegrees: CGFloat(quarter * 90))
        transform.translate(x: -512, y: -512)
        func point(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
            transform.transform(NSPoint(x: x, y: y))
        }
        path.line(to: point(633, 100))
        path.curve(to: point(858, 166), controlPoint1: point(752, 100), controlPoint2: point(812, 120))
        path.curve(to: point(924, 391), controlPoint1: point(904, 212), controlPoint2: point(924, 272))
    }
    path.close()
    return path
}

// A single horizon crossing both panes makes them read as the same picture.
private func horizon() -> NSBezierPath {
    let path = NSBezierPath()
    path.move(to: NSPoint(x: 142, y: 443))
    path.curve(to: NSPoint(x: 540, y: 552),
               controlPoint1: NSPoint(x: 370, y: 419),
               controlPoint2: NSPoint(x: 414, y: 512))
    path.curve(to: NSPoint(x: 886, y: 490),
               controlPoint1: NSPoint(x: 673, y: 590),
               controlPoint2: NSPoint(x: 785, y: 510))
    path.line(to: NSPoint(x: 886, y: 180))
    path.line(to: NSPoint(x: 142, y: 180))
    path.close()
    return path
}

private func drawIcon(pixels: Int) {
    let small = pixels <= 32
    let tile = tileShape()
    shadow(tile, tint: 0x28416D, blur: 19, dy: -11, opacity: 0.28)
    gradient(tile, [color(0xFFFFFF), color(0xF6FAFF), color(0xDFE8F6)], angle: -78)
    clipped(to: tile) {
        glow(0xFFFFFF, at: NSPoint(x: 252, y: 804), radius: 645, alpha: 0.94)
        glow(0xB8F8FF, at: NSPoint(x: 340, y: 422), radius: 360, alpha: 0.40)
        glow(0xB6BCFF, at: NSPoint(x: 665, y: 307), radius: 300, alpha: 0.28)
        if !small {
            stroke(tile, 0xFFFFFF, 0.72, width: 14)
            stroke(tile, 0x5771A2, 0.19, width: 3)
        }
    }

    let wide = rounded(NSRect(x: 190, y: 395, width: 551, height: 377), 82)
    shadow(wide, tint: 0x006BDA, blur: 42, dy: -24, opacity: 0.26)
    shadow(wide, tint: 0x0045AB, blur: 8, dy: -5, opacity: 0.16)
    gradient(wide, [color(0x14E4DF), color(0x08BEF3), color(0x0878ED)], angle: -50)
    clipped(to: wide) {
        glow(0x7DFFED, at: NSPoint(x: 260, y: 782), radius: 344, alpha: 0.74)
        glow(0x2853EF, at: NSPoint(x: 692, y: 411), radius: 353, alpha: 0.95)
        gradient(horizon(), [color(0x8AFFFF, 0.77), color(0x36A1FF, 0.41),
                              color(0x5845FF, 0.40)], angle: -51)
        glow(0x84FFFF, at: NSPoint(x: 269, y: 425), radius: 198, alpha: 0.49)
        if !small {
            stroke(horizon(), 0xF0FFFF, 0.22, width: 2)
            stroke(wide, 0xFFFFFF, 0.44, width: 9)
            stroke(wide, 0x018BCD, 0.42, width: 3)
        }
    }

    if pixels >= 32 {
        let signal = NSBezierPath()
        // At 32 px the dot and both arcs sit on pixel centers, a full pixel apart.
        let origin = small ? NSPoint(x: 368, y: 560) : NSPoint(x: 373, y: 559)
        let radii: [CGFloat] = small ? [64, 128] : [51, 101]
        for radius in radii {
            signal.move(to: NSPoint(x: origin.x + radius * cos(.pi / 4),
                                    y: origin.y + radius * sin(.pi / 4)))
            signal.appendArc(withCenter: origin, radius: radius, startAngle: 45, endAngle: 135)
        }
        signal.lineCapStyle = .round
        stroke(signal, 0xFFFFFF, 0.94, width: small ? 32 : 21)
        color(0xFFFFFF, 0.94).setFill()
        NSBezierPath(ovalIn: NSRect(x: origin.x - 15, y: origin.y - 15, width: 30, height: 30)).fill()
    }

    let handset = NSRect(x: 560, y: 248, width: 269, height: 439)
    let edge: CGFloat = small ? 15 : 7
    let rim = rounded(handset.insetBy(dx: -edge, dy: -edge), 72 + edge)
    shadow(rim, tint: 0x2931A1, blur: 38, dy: -23, opacity: 0.34)
    shadow(rim, tint: 0x2737B4, blur: 10, dy: -6, opacity: 0.23)
    gradient(rim, [color(0xFFFFFF), color(0xE8F7FF), color(0xC2CBFF)], angle: -61)
    let phone = rounded(handset, 72)
    gradient(phone, [color(0x389EFF), color(0x464FF1), color(0x7535E6)], angle: -58)
    clipped(to: phone) {
        glow(0x83EBFF, at: NSPoint(x: 544, y: 700), radius: 224, alpha: 0.87)
        glow(0xC388FF, at: NSPoint(x: 863, y: 594), radius: 172, alpha: 0.86)
        gradient(horizon(), [color(0x71E7FF, 0.79), color(0x4075FA, 0.62),
                                color(0x772AE0, 0.35)], angle: -56)
        glow(0x56CEFF, at: NSPoint(x: 555, y: 444), radius: 141, alpha: 0.45)
        glow(0xAC79FF, at: NSPoint(x: 791, y: 201), radius: 232, alpha: 0.66)
        if !small {
            stroke(horizon(), 0xEEFFFF, 0.23, width: 2)
            stroke(phone, 0xF2F6FF, 0.30, width: 9)
            stroke(phone, 0x433AD5, 0.44, width: 3)
        }
        if pixels >= 32 {
            let bar = pixels <= 64
                ? NSRect(x: 640, y: 288, width: 112, height: 1024 / CGFloat(pixels))
                : NSRect(x: handset.midX - 53, y: handset.minY + 31, width: 106, height: 11)
            color(0xFFFFFF, 0.94).setFill()
            rounded(bar, bar.height / 2).fill()
        }
    }
}

private enum IconError: Error {
    case invalidArguments
    case bitmapUnavailable
    case pngEncodingFailed
}

private func render(_ pixels: Int) throws -> Data {
    guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                        isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
                                        bitsPerPixel: 0),
          let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
        throw IconError.bitmapUnavailable
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    let scale = CGFloat(pixels) / 1024
    context.cgContext.scaleBy(x: scale, y: scale)
    drawIcon(pixels: pixels)
    NSGraphicsContext.restoreGraphicsState()
    guard let png = bitmap.representation(using: .png, properties: [:]) else {
        throw IconError.pngEncodingFailed
    }
    return png
}

guard CommandLine.arguments.count == 2, CommandLine.arguments[1].hasSuffix(".iconset") else {
    FileHandle.standardError.write(Data("Usage: swift Icon.swift /path/to/HongYing.iconset\n".utf8))
    throw IconError.invalidArguments
}
let destination = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    for multiplier in 1...2 {
        let suffix = multiplier == 2 ? "@2x" : ""
        let path = destination.appendingPathComponent("icon_\(size)x\(size)\(suffix).png")
        try render(size * multiplier).write(to: path, options: .atomic)
    }
}
