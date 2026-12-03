import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

typealias F = CGFloat
typealias P = CGPoint
typealias C = CGColor
typealias Pal = (C, C, C?, C, C)

let sp = CGColorSpace(name: CGColorSpace.sRGB)!
func rgb(_ h: UInt32, _ a: F = 1) -> C { C(srgbRed: F(h >> 16 & 255) / 255, green: F(h >> 8 & 255) / 255, blue: F(h & 255) / 255, alpha: a) }
func pt(_ x: F, _ y: F) -> P { .init(x: x, y: y) }
func dia(_ s: F, _ r: F, _ c: P) -> CGPath {
  var t = CGAffineTransform(translationX: c.x, y: c.y).rotated(by: .pi / 4)
  return .init(roundedRect: .init(x: -s / 2, y: -s / 2, width: s, height: s), cornerWidth: r, cornerHeight: r, transform: &t)
}
func squircle(_ rc: CGRect, _ r: F) -> CGPath {
  let bud = min(rc.width, rc.height) / 2, s = min(0.6, bud / r - 1), p = min((1 + s) * r, bud)
  let arc = 90 * (1 - s) * .pi / 180, al = sin(arc / 2) * r * 2.0.squareRoot()
  let c = r * tan((.pi / 2 - arc) / 4) * cos(45 * s * .pi / 180), d = c * tan(45 * s * .pi / 180)
  let b = (p - al - c - d) / 3, a = 2 * b, k = 4 / 3 * tan(arc / 4), st = .pi / 4 - arc / 2, et = .pi / 4 + arc / 2, path = CGMutablePath()
  for (i, (o, ca, sa)) in [(pt(rc.maxX - p, rc.minY), 1.0, 0.0), (pt(rc.maxX, rc.maxY - p), 0, 1), (pt(rc.minX + p, rc.maxY), -1, 0), (pt(rc.minX, rc.minY + p), 0, -1)].enumerated() {
    let at: (P, F, F) -> P = { pt($0.x + $1 * ca - $2 * sa, $0.y + $1 * sa + $2 * ca) }
    if i == 0 { path.move(to: o) } else { path.addLine(to: o) }
    let p1 = at(o, a + b + c, d), p2 = at(p1, al, al)
    path.addCurve(to: p1, control1: at(o, a, 0), control2: at(o, a + b, 0))
    path.addCurve(to: p2, control1: at(p1, k * r * cos(st), k * r * sin(st)), control2: at(p2, -k * r * cos(et), -k * r * sin(et)))
    path.addCurve(to: at(p2, d, a + b + c), control1: at(p2, d, c), control2: at(p2, d, b + c))
  }
  path.closeSubpath()
  return path
}
func img(_ sz: Int, _ f: (CGContext) -> Void) -> CGImage {
  let c = CGContext(data: nil, width: sz, height: sz, bitsPerComponent: 8, bytesPerRow: 0, space: sp, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
  c.interpolationQuality = .high
  f(c)
  return c.makeImage()!
}
func g(_ c: CGContext, _ clip: CGPath? = nil, _ f: () -> Void) {
  c.saveGState()
  if let clip {
    c.addPath(clip)
    c.clip()
  }
  f()
  c.restoreGState()
}
func draw(_ c: CGContext, _ p: CGPath, _ col: C? = nil, _ w: F = 0, _ cap: CGLineCap = .butt) {
  c.addPath(p)
  if w > 0 {
    c.setStrokeColor(col!)
    c.setLineWidth(w)
    c.setLineCap(cap)
    c.strokePath()
  } else {
    if let col { c.setFillColor(col) }
    c.fillPath()
  }
}
func line(_ c: CGContext, _ a: P, _ b: P, _ col: C, _ w: F) {
  let p = CGMutablePath()
  p.addLines(between: [a, b])
  draw(c, p, col, w, .round)
}
let pals: [(String, Pal)] = [
  ("light", (rgb(0xFFFFFF), rgb(0xEEF0F4), rgb(0xDCDFE6), rgb(0xA3A8B3), rgb(0xF2553D))),
  ("dark", (rgb(0x2E2E36), rgb(0x16161B), nil, rgb(0xA3A8B3), rgb(0xF2553D))),
  ("tinted", (rgb(0x3B404B), rgb(0x23272F), nil, rgb(0xC9CED8, 0.5), rgb(0xC9CED8))),
]
func render(_ size: Int, _ pal: Pal, _ layer: String? = nil) -> CGImage {
  let sz = F(size), sm = size <= 32, sc = sz / 1024, m = sm ? (100 * sc).rounded() : 100 * sc, bd = CGRect(x: m, y: m, width: sz - 2 * m, height: sz - 2 * m), u = bd.width / 100, lw = sm ? max(1, (5 * u).rounded()) : 5 * u
  let ct = sm && Int(lw) % 2 == 1 ? pt(bd.midX.rounded(.down) + 0.5, bd.midY.rounded(.down) + 0.5) : pt(bd.midX, bd.midY)
  func flp(_ p: CGPath) -> CGPath {
    var t = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: sz)
    return p.copy(using: &t) ?? p
  }
  let bp = flp(squircle(bd, bd.width * 185 / 824))
  return img(size) { c in
    if layer == nil && !sm {
      g(c) {
        c.setShadow(offset: .init(width: 0, height: -10 * sc), blur: 28 * sc, color: rgb(0, 0.3))
        draw(c, bp, rgb(0xFFFFFF))
      }
    }
    if layer == nil || layer == "background" { g(c, bp) { c.drawLinearGradient(CGGradient(colorsSpace: sp, colors: [pal.0, pal.1] as CFArray, locations: [0, 1])!, start: pt(0, sz - bd.minY), end: pt(0, sz - bd.maxY), options: []) } }
    if layer == nil, let b = pal.2 { g(c, bp) { draw(c, bp, b, (sm ? 1 : max(2 * sc, 1)) * 2) } }
    if layer == nil || layer == "line" { g(c) { line(c, pt(bd.minX + 14 * u, sz - ct.y), pt(bd.minX + 86 * u, sz - ct.y), pal.3, lw) } }
    if layer == nil || layer == "diamond" { g(c) { draw(c, flp(dia(26 * u, 6 * u, ct)), pal.4) } }
  }
}
func menuBar(_ px: Int) -> CGImage {
  let k = F(px) / 18, blk = rgb(0), ct = pt(9 * k, 9 * k)
  return img(px) { c in
    line(c, pt(1.5 * k, ct.y), pt(16.5 * k, ct.y), blk, 2 * k)
    g(c) {
      c.setBlendMode(.clear)
      draw(c, dia(9 * k, 2.5 * k, ct))
    }
    draw(c, dia(7 * k, 1.5 * k, ct), blk)
  }
}
func png(_ i: CGImage, _ u: URL, _ dpi: Double = 72) throws {
  guard let d = CGImageDestinationCreateWithURL(u as CFURL, UTType.png.identifier as CFString, 1, nil) else { throw CocoaError(.fileWriteUnknown) }
  CGImageDestinationAddImage(d, i, [kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi] as CFDictionary)
  guard CGImageDestinationFinalize(d) else { throw CocoaError(.fileWriteUnknown) }
}
guard CommandLine.arguments.count == 2 else {
  FileHandle.standardError.write(Data("usage: swift scripts/icon/render-icon.swift <outdir>\n".utf8))
  exit(64)
}
let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true), iset = root.appending(path: "AppIcon.iconset"), br = root.appending(path: "brand")
for d in [iset, br] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
for n in [16, 32, 128, 256, 512] {
  try png(render(n, pals[0].1), iset.appending(path: "icon_\(n)x\(n).png"))
  try png(render(n * 2, pals[0].1), iset.appending(path: "icon_\(n)x\(n)@2x.png"), 144)
}
for (n, p) in pals { try png(render(1024, p), br.appending(path: "appicon-\(n)-1024.png")) }
for l in ["background", "line", "diamond"] { try png(render(1024, pals[0].1, l), br.appending(path: "layer-\(l).png")) }
try png(menuBar(18), br.appending(path: "menubar-diamond.png"))
try png(menuBar(36), br.appending(path: "menubar-diamond@2x.png"), 144)
