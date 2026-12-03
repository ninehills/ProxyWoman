import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB)!
func srgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: a)
}
func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }

extension CGContext {
    func inGState(_ body: () -> Void) {
        saveGState()
        body()
        restoreGState()
    }
    func fill(_ path: CGPath, color: CGColor) {
        addPath(path)
        setFillColor(color)
        fillPath()
    }
    func stroke(_ path: CGPath, color: CGColor, width: CGFloat, cap: CGLineCap = .butt) {
        addPath(path)
        setStrokeColor(color)
        setLineWidth(width)
        setLineCap(cap)
        strokePath()
    }
}

struct Palette {
    let top, bottom: CGColor, border: CGColor?, line, diamond: CGColor
    static let light = Palette(top: srgb(0xFFFFFF), bottom: srgb(0xEEF0F4), border: srgb(0xDCDFE6), line: srgb(0xA3A8B3), diamond: srgb(0xF2553D))
    static let dark = Palette(top: srgb(0x2E2E36), bottom: srgb(0x16161B), border: nil, line: srgb(0xA3A8B3), diamond: srgb(0xF2553D))
    static let tinted = Palette(top: srgb(0x3B404B), bottom: srgb(0x23272F), border: nil, line: srgb(0xC9CED8, 0.5), diamond: srgb(0xC9CED8))
}

func diamondPath(_ side: CGFloat, _ r: CGFloat, _ c: CGPoint) -> CGPath {
    var t = CGAffineTransform(translationX: c.x, y: c.y).rotated(by: .pi / 4)
    return CGPath(roundedRect: CGRect(x: -side / 2, y: -side / 2, width: side, height: side), cornerWidth: r, cornerHeight: r, transform: &t)
}

func linePath(_ a: CGPoint, _ b: CGPoint) -> CGPath {
    let p = CGMutablePath()
    p.move(to: a)
    p.addLine(to: b)
    return p
}

func squircle(_ rect: CGRect, r: CGFloat, smooth raw: CGFloat) -> CGPath {
    let budget = min(rect.width, rect.height) / 2, s = min(raw, budget / r - 1), p = min((1 + s) * r, budget)
    let arc = 90 * (1 - s) * .pi / 180, arcLen = sin(arc / 2) * r * 2.0.squareRoot()
    let c = r * tan((.pi / 2 - arc) / 4) * cos(45 * s * .pi / 180), d = c * tan(45 * s * .pi / 180)
    let b = (p - arcLen - c - d) / 3, a = 2 * b, k = 4.0 / 3.0 * tan(arc / 4)
    let st = CGFloat.pi / 4 - arc / 2, et = CGFloat.pi / 4 + arc / 2, path = CGMutablePath()
    let corners: [(CGPoint, CGFloat, CGFloat)] = [
        (pt(rect.maxX - p, rect.minY), 1, 0), (pt(rect.maxX, rect.maxY - p), 0, 1),
        (pt(rect.minX + p, rect.maxY), -1, 0), (pt(rect.minX, rect.minY + p), 0, -1),
    ]
    for (i, (start, ca, sa)) in corners.enumerated() {
        func at(_ o: CGPoint, _ x: CGFloat, _ y: CGFloat) -> CGPoint { pt(o.x + x * ca - y * sa, o.y + x * sa + y * ca) }
        if i == 0 { path.move(to: start) } else { path.addLine(to: start) }
        let p1 = at(start, a + b + c, d), p2 = at(p1, arcLen, arcLen)
        path.addCurve(to: p1, control1: at(start, a, 0), control2: at(start, a + b, 0))
        path.addCurve(to: p2, control1: at(p1, k * r * cos(st), k * r * sin(st)), control2: at(p2, -k * r * cos(et), -k * r * sin(et)))
        path.addCurve(to: at(p2, d, a + b + c), control1: at(p2, d, c), control2: at(p2, d, b + c))
    }
    path.closeSubpath()
    return path
}

func makeContext(_ size: Int) -> CGContext {
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: srgbSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.interpolationQuality = .high
    return ctx
}

func renderIcon(_ size: Int, _ pal: Palette, layer: String? = nil) -> CGImage {
    let sz = CGFloat(size), small = size <= 32, scale = sz / 1024, m = small ? (100 * scale).rounded() : 100 * scale
    let body = CGRect(x: m, y: m, width: sz - 2 * m, height: sz - 2 * m), u = body.width / 100
    let lw = small ? max(1, (5 * u).rounded()) : 5 * u
    let center = small && Int(lw) % 2 == 1 ? pt(body.midX.rounded(.down) + 0.5, body.midY.rounded(.down) + 0.5) : pt(body.midX, body.midY)
    func flip(_ path: CGPath) -> CGPath {
        var t = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: sz)
        return path.copy(using: &t) ?? path
    }
    let bodyP = flip(squircle(body, r: body.width * 185 / 824, smooth: 0.6)), ctx = makeContext(size)
    if layer == nil && !small {
        ctx.inGState {
            ctx.setShadow(offset: CGSize(width: 0, height: -10 * scale), blur: 28 * scale, color: srgb(0, 0.30))
            ctx.fill(bodyP, color: srgb(0xFFFFFF))
        }
    }
    if layer == nil || layer == "background" {
        let grad = CGGradient(colorsSpace: srgbSpace, colors: [pal.top, pal.bottom] as CFArray, locations: [0, 1])!
        ctx.inGState {
            ctx.addPath(bodyP)
            ctx.clip()
            ctx.drawLinearGradient(grad, start: pt(0, sz - body.minY), end: pt(0, sz - body.maxY), options: [])
        }
    }
    if layer == nil, let border = pal.border {
        ctx.inGState {
            ctx.addPath(bodyP)
            ctx.clip()
            ctx.stroke(bodyP, color: border, width: (small ? 1 : max(2 * scale, 1)) * 2)
        }
    }
    if layer == nil || layer == "line" {
        ctx.inGState { ctx.stroke(flip(linePath(pt(body.minX + 14 * u, center.y), pt(body.minX + 86 * u, center.y))), color: pal.line, width: lw, cap: .round) }
    }
    if layer == nil || layer == "diamond" {
        ctx.inGState { ctx.fill(flip(diamondPath(26 * u, 6 * u, center)), color: pal.diamond) }
    }
    return ctx.makeImage()!
}

func renderMenuBar(_ px: Int) -> CGImage {
    let k = CGFloat(px) / 18, ctx = makeContext(px), black = srgb(0), c = pt(9 * k, 9 * k)
    ctx.stroke(linePath(pt(1.5 * k, c.y), pt(16.5 * k, c.y)), color: black, width: 2 * k, cap: .round)
    ctx.inGState {
        ctx.setBlendMode(.clear)
        ctx.addPath(diamondPath(9 * k, 2.5 * k, c))
        ctx.fillPath()
    }
    ctx.fill(diamondPath(7 * k, 1.5 * k, c), color: black)
    return ctx.makeImage()!
}

func writePNG(_ img: CGImage, _ url: URL, dpi: Double = 72) throws {
    guard let dst = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { throw CocoaError(.fileWriteUnknown) }
    CGImageDestinationAddImage(dst, img, [kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi] as CFDictionary)
    guard CGImageDestinationFinalize(dst) else { throw CocoaError(.fileWriteUnknown) }
}
guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: swift scripts/icon/render-icon.swift <outdir>\n".utf8))
    exit(64)
}
let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let iconset = root.appendingPathComponent("AppIcon.iconset", isDirectory: true), brand = root.appendingPathComponent("brand", isDirectory: true)
for dir in [iconset, brand] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
for (n, px) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128), ("128x128@2x", 256), ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)] {
    try writePNG(renderIcon(px, .light), iconset.appendingPathComponent("icon_\(n).png"), dpi: n.hasSuffix("@2x") ? 144 : 72)
}
for (name, pal) in [("light", Palette.light), ("dark", .dark), ("tinted", .tinted)] { try writePNG(renderIcon(1024, pal), brand.appendingPathComponent("appicon-\(name)-1024.png")) }
for layer in ["background", "line", "diamond"] { try writePNG(renderIcon(1024, .light, layer: layer), brand.appendingPathComponent("layer-\(layer).png")) }
try writePNG(renderMenuBar(18), brand.appendingPathComponent("menubar-diamond.png"))
try writePNG(renderMenuBar(36), brand.appendingPathComponent("menubar-diamond@2x.png"), dpi: 144)
print("Rendered icons into \(root.path)")
