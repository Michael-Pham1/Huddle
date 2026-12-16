// Draws Huddle's app icon (a stack of windows, the front one with a tab bar) and writes AppIcon.icns.
// Run from the repo root: ./assets/make.sh (writes assets/AppIcon.icns and assets/icon.png).
import AppKit

func rgb(_ h: UInt32, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((h >> 16) & 255) / 255, green: CGFloat((h >> 8) & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: a)
}
func rr(_ r: CGRect, _ radius: CGFloat) -> NSBezierPath { NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius) }
func shadowed(_ blur: CGFloat, _ dy: CGFloat, _ alpha: CGFloat, _ draw: () -> Void) {
    NSGraphicsContext.saveGraphicsState()
    let s = NSShadow(); s.shadowColor = .black.withAlphaComponent(alpha); s.shadowBlurRadius = blur; s.shadowOffset = .init(width: 0, height: dy); s.set()
    draw()
    NSGraphicsContext.restoreGraphicsState()
}

/// The icon on a 1024 canvas (macOS grid: an 824 pt body inset 100 pt).
func drawIcon() {
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    shadowed(28, -12, 0.35) { rr(body, 185).fill() }
    NSGradient(starting: rgb(0x8E3BA6), ending: rgb(0x2A0B3C))!.draw(in: rr(body, 185), angle: -90)
    let rim = rr(body.insetBy(dx: 3, dy: 3), 182); rim.lineWidth = 6; rgb(0xFFFFFF, 0.25).setStroke(); rim.stroke()

    // Two windows peeking out behind the front one.
    let front = CGRect(x: 222, y: 236, width: 580, height: 440)
    for k: CGFloat in [2, 1] {
        rgb(0xFFFFFF, k == 1 ? 0.7 : 0.45).setFill()
        rr(CGRect(x: front.minX + 44 * k, y: front.minY + 64 * k, width: front.width - 88 * k, height: front.height), 52).fill()
    }
    shadowed(24, -10, 0.3) { rgb(0xFFFFFF).setFill(); rr(front, 56).fill() }

    // Tab bar: one pill per app, the active one solid.
    let tabColors: [UInt32] = [0x34C759, 0x0A84FF, 0xFF9F0A]
    let strip = CGRect(x: front.minX + 20, y: front.maxY - 96, width: front.width - 40, height: 76)
    let gap: CGFloat = 12, w = (strip.width - 2 * gap) / 3
    for (i, c) in tabColors.enumerated() {
        let tab = CGRect(x: strip.minX + CGFloat(i) * (w + gap), y: strip.minY, width: w, height: strip.height)
        (i == 0 ? rgb(c) : rgb(c).blended(withFraction: 0.55, of: .white)!).setFill(); rr(tab, 38).fill()
        rgb(0xFFFFFF, i == 0 ? 0.9 : 0.95).setFill()
        rr(CGRect(x: tab.minX + 26, y: tab.midY - 9, width: tab.width - (i == 0 ? 52 : 70), height: 18), 9).fill()
    }
    // Window content.
    rgb(0xDDE1EC).setFill()
    for (i, lw) in [300, 420, 250, 360].enumerated() {
        rr(CGRect(x: front.minX + 52, y: front.maxY - 150 - CGFloat(i) * 62, width: CGFloat(lw), height: 30), 15).fill()
    }
}

func png(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = ctx
    ctx.cgContext.scaleBy(x: CGFloat(px) / 1024, y: CGFloat(px) / 1024)
    drawIcon()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let fm = FileManager.default
let iconset = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("AppIcon.iconset")
try? fm.removeItem(at: iconset)
try! fm.createDirectory(at: iconset, withIntermediateDirectories: true)
for pt in [16, 32, 128, 256, 512] {
    try! png(pt).write(to: iconset.appendingPathComponent("icon_\(pt)x\(pt).png"))
    try! png(pt * 2).write(to: iconset.appendingPathComponent("icon_\(pt)x\(pt)@2x.png"))
}
try! png(512).write(to: URL(fileURLWithPath: "assets/icon.png"))
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", "assets/AppIcon.icns"]
try! p.run(); p.waitUntilExit()
print(p.terminationStatus == 0 ? "Wrote assets/AppIcon.icns and assets/icon.png" : "iconutil failed")
