// Draws the README visuals (mock scenes in Huddle's style, placeholder content only) into the folder given.
// Run from the repo root: ./assets/make.sh visuals (or "dmg" for the installer window's background)
import AppKit

// Top-left coordinates (flipped context), points; rendered at 2x.
func rgb(_ h: UInt32, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((h >> 16) & 255) / 255, green: CGFloat((h >> 8) & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: a)
}
func rr(_ r: CGRect, _ rad: CGFloat) -> NSBezierPath { NSBezierPath(roundedRect: r, xRadius: rad, yRadius: rad) }
func fill(_ r: CGRect, _ rad: CGFloat, _ c: NSColor) { c.setFill(); rr(r, rad).fill() }
func shadowed(_ blur: CGFloat, _ dy: CGFloat, _ a: CGFloat, _ f: () -> Void) {
    NSGraphicsContext.saveGraphicsState()
    let s = NSShadow(); s.shadowColor = .black.withAlphaComponent(a); s.shadowBlurRadius = blur; s.shadowOffset = .init(width: 0, height: -dy); s.set()
    f(); NSGraphicsContext.restoreGraphicsState()
}
func text(_ s: String, _ p: CGPoint, _ size: CGFloat, _ weight: NSFont.Weight = .regular, _ c: NSColor = .white, maxW: CGFloat? = nil) {
    let para = NSMutableParagraphStyle(); para.lineBreakMode = .byTruncatingTail
    let a: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: c, .paragraphStyle: para]
    let str = NSAttributedString(string: s, attributes: a)
    let h = str.size().height
    str.draw(with: CGRect(x: p.x, y: p.y - h / 2, width: maxW ?? 1000, height: h), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
}
func textW(_ s: String, _ size: CGFloat, _ weight: NSFont.Weight = .regular) -> CGFloat {
    (s as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: weight)]).width
}
func appIcon(_ name: String, _ r: CGRect) {
    let paths = ["/System/Applications/\(name).app", "/Applications/\(name).app", "/System/Applications/Utilities/\(name).app"]
    guard let p = paths.first(where: { FileManager.default.fileExists(atPath: $0) }) else { fill(r, r.width * 0.22, .gray); return }
    NSWorkspace.shared.icon(forFile: p).draw(in: r, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
}
func symbol(_ name: String, _ r: CGRect, _ c: NSColor = .white, weight: NSFont.Weight = .medium) {
    guard let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: r.height, weight: weight).applying(.init(paletteColors: [c]))) else { return }
    let s = img.size, k = min(r.width / s.width, r.height / s.height)
    let d = CGRect(x: r.midX - s.width * k / 2, y: r.midY - s.height * k / 2, width: s.width * k, height: s.height * k)
    img.draw(in: d, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
}
func badge(_ n: String, at p: CGPoint) {
    let r = CGRect(x: p.x - 8, y: p.y - 8, width: 16, height: 16)
    fill(r, 8, rgb(0xFF3B30)); text(n, CGPoint(x: r.midX - textW(n, 10, .bold) / 2, y: r.midY), 10, .bold)
}

// Desktop wallpaper: the icon's plum, with soft light blobs.
func wallpaper(_ size: CGSize) {
    NSGradient(starting: rgb(0x9A45B5), ending: rgb(0x1E0830))!.draw(in: CGRect(origin: .zero, size: size), angle: 70)
    for (x, y, r, c, a) in [(0.15, 0.2, 0.45, 0xFF6FA8, 0.35), (0.85, 0.85, 0.5, 0x5B6CFF, 0.35), (0.7, 0.1, 0.3, 0xFFB36B, 0.18)] as [(CGFloat, CGFloat, CGFloat, UInt32, CGFloat)] {
        let rad = r * size.width, c0 = CGPoint(x: x * size.width, y: y * size.height)
        NSGradient(starting: rgb(c, a), ending: rgb(c, 0))!.draw(fromCenter: c0, radius: 0, toCenter: c0, radius: rad, options: [])
    }
}
// Liquid Glass stand-in: a light, translucent panel with a bright rim.
func glass(_ r: CGRect, _ rad: CGFloat) {
    shadowed(18, 6, 0.25) { fill(r, rad, rgb(0x2A1038, 0.35)) }
    NSGradient(starting: rgb(0xFFFFFF, 0.22), ending: rgb(0xFFFFFF, 0.10))!.draw(in: rr(r, rad), angle: -90)
    let p = rr(r.insetBy(dx: 0.5, dy: 0.5), rad); p.lineWidth = 1; rgb(0xFFFFFF, 0.45).setStroke(); p.stroke()
}
/// An app window with a generic two-pane layout (list + detail), placeholder content only.
func window(_ r: CGRect, accent: UInt32, rows: Int = 7, lights: Bool = true, radius: CGFloat = 14) {
    shadowed(40, 18, 0.45) { fill(r, radius, rgb(0xFFFFFF)) }
    NSGraphicsContext.saveGraphicsState(); rr(r, radius).addClip()
    let list = CGRect(x: r.minX, y: r.minY, width: min(250, r.width * 0.34), height: r.height)
    fill(list, 0, rgb(0xF3F2F7))
    if lights { for (i, c) in [0xFF5F57, 0xFEBC2E, 0x28C840].enumerated() { fill(CGRect(x: r.minX + 16 + CGFloat(i) * 20, y: r.minY + 16, width: 12, height: 12), 6, rgb(UInt32(c))) } }
    for i in 0..<rows {
        let y = r.minY + 52 + CGFloat(i) * 58
        if y + 50 > r.maxY { break }
        if i == 1 { fill(CGRect(x: list.minX + 8, y: y - 4, width: list.width - 16, height: 52), 9, rgb(accent, 0.16)) }
        fill(CGRect(x: list.minX + 18, y: y + 6, width: 30, height: 30), 15, rgb(accent, 0.35 + 0.08 * CGFloat(i % 3)))
        fill(CGRect(x: list.minX + 58, y: y + 8, width: list.width * (0.45 + 0.1 * CGFloat(i % 3)), height: 9), 4.5, rgb(0x3A3A44, 0.55))
        fill(CGRect(x: list.minX + 58, y: y + 25, width: list.width * (0.55 - 0.08 * CGFloat(i % 2)), height: 8), 4, rgb(0x3A3A44, 0.22))
    }
    let dx = list.maxX + 32
    fill(CGRect(x: dx, y: r.minY + 34, width: (r.maxX - dx) * 0.5, height: 16), 8, rgb(0x2A2A33, 0.7))
    for i in 0..<9 {
        let y = r.minY + 80 + CGFloat(i) * 30
        if y + 10 > r.maxY - 20 { break }
        fill(CGRect(x: dx, y: y, width: (r.maxX - dx - 40) * [0.92, 0.8, 0.95, 0.6, 0.0, 0.88, 0.7, 0.93, 0.5][i], height: 9), 4.5, rgb(0x3A3A44, 0.2))
    }
    NSGraphicsContext.restoreGraphicsState()
}
struct Tab { var app: String; var name: String; var sub: String = ""; var badge: String? = nil }
let groupIcons = ["briefcase.fill", "bubble.left.and.bubble.right.fill"]
/// The group switcher: one square per group, the bar's own highlighted.
func switcher(_ origin: CGPoint, size: CGFloat, current: Int) -> CGRect {
    var last = CGRect.zero
    for (i, s) in groupIcons.enumerated() {
        let r = CGRect(x: origin.x + CGFloat(i) * (size + 4), y: origin.y, width: size, height: size)
        if i == current { fill(r, 8, rgb(0xFFFFFF, 0.2)) }
        symbol(s, r.insetBy(dx: size * 0.24, dy: size * 0.24), rgb(0xFFFFFF, i == current ? 1 : 0.7))
        last = r
    }
    return last
}
/// Top bar: name, group switcher, divider, tabs, +.
func topBar(_ r: CGRect, name: String, tabs: [Tab], active: Int) {
    glass(r, 14)
    var x = r.minX + 16
    text(name, CGPoint(x: x, y: r.midY), 13, .bold); x += textW(name, 13, .bold) + 10
    let sw = switcher(CGPoint(x: x, y: r.minY + 6), size: r.height - 12, current: 0)
    x = sw.maxX + 9; fill(CGRect(x: x, y: r.minY + 11, width: 1, height: r.height - 22), 0.5, rgb(0xFFFFFF, 0.35)); x += 9
    let tw = min(150, (r.maxX - x - 36) / CGFloat(tabs.count))
    for (i, t) in tabs.enumerated() {
        let tr = CGRect(x: x + CGFloat(i) * tw, y: r.minY + 4, width: tw - 4, height: r.height - 8)
        if i == active { fill(tr, tr.height / 2, rgb(0xFFFFFF, 0.24)) }
        appIcon(t.app, CGRect(x: tr.minX + 10, y: tr.midY - 10, width: 20, height: 20))
        if let b = t.badge { badge(b, at: CGPoint(x: tr.minX + 29, y: tr.midY - 9)) }
        text(t.name, CGPoint(x: tr.minX + 36, y: tr.midY), 12.5, i == active ? .semibold : .regular, rgb(0xFFFFFF, i == active ? 1 : 0.8), maxW: tr.width - 44)
    }
    symbol("plus", CGRect(x: r.maxX - 30, y: r.midY - 7, width: 14, height: 14), rgb(0xFFFFFF, 0.8))
}
/// Sidebar with titles: name, rows (icon, name, window title), Add Window, group switcher, width buttons.
func sidebar(_ r: CGRect, name: String, tabs: [Tab], active: Int) {
    glass(r, 16)
    text(name, CGPoint(x: r.minX + 16, y: r.minY + 26), 14, .bold)
    for (i, t) in tabs.enumerated() {
        let row = CGRect(x: r.minX + 6, y: r.minY + 48 + CGFloat(i) * 46, width: r.width - 12, height: 42)
        if i == active { fill(row, 11, rgb(0xFFFFFF, 0.24)) }
        appIcon(t.app, CGRect(x: row.minX + 8, y: row.midY - 13, width: 26, height: 26))
        if let b = t.badge { badge(b, at: CGPoint(x: row.minX + 32, y: row.midY - 11)) }
        text(t.name, CGPoint(x: row.minX + 42, y: row.midY - 7), 12.5, i == active ? .semibold : .medium, maxW: row.width - 50)
        text(t.sub, CGPoint(x: row.minX + 42, y: row.midY + 8), 10.5, .regular, rgb(0xFFFFFF, 0.65), maxW: row.width - 50)
    }
    let add = CGRect(x: r.minX + 6, y: r.minY + 48 + CGFloat(tabs.count) * 46, width: r.width - 12, height: 36)
    symbol("plus", CGRect(x: add.minX + 14, y: add.midY - 7, width: 14, height: 14), rgb(0xFFFFFF, 0.75))
    text("Add Window", CGPoint(x: add.minX + 42, y: add.midY), 12, .regular, rgb(0xFFFFFF, 0.75))
    // Footer: the group switcher and the width buttons, two labelled lists with their headers on the divider lines.
    let h: CGFloat = 28
    func list(_ header: String, _ items: [(symbol: String, label: String)], current: Int, top: CGFloat) {
        text(header, CGPoint(x: r.minX + 14, y: top - 9), 9, .semibold, rgb(0xFFFFFF, 0.6))
        let x = r.minX + 14 + textW(header, 9, .semibold) + 6
        fill(CGRect(x: x, y: top - 9, width: r.maxX - 14 - x, height: 1), 0.5, rgb(0xFFFFFF, 0.3))
        for (i, item) in items.enumerated() {
            let row = CGRect(x: r.minX + 6, y: top + CGFloat(i) * (h + 2), width: r.width - 12, height: h), on = i == current
            if on { fill(row, 8, rgb(0xFFFFFF, 0.2)) }
            symbol(item.symbol, CGRect(x: row.minX + 14, y: row.midY - 7, width: 14, height: 14), rgb(0xFFFFFF, on ? 1 : 0.7))
            text(item.label, CGPoint(x: row.minX + 42, y: row.midY), 12, on ? .medium : .regular, rgb(0xFFFFFF, on ? 1 : 0.75))
        }
    }
    let sizes = r.maxY - 8 - 2 * h - 2
    list("TAB SIZE", [("square.grid.2x2", "Compact"), ("text.alignleft", "Wide")], current: 1, top: sizes)
    list("GROUPS", [(groupIcons[0], "Work"), (groupIcons[1], "Chat")], current: 1, top: sizes - 17 - 2 * h - 2)
}

let work = [Tab(app: "Mail", name: "Mail", badge: "4"), Tab(app: "Calendar", name: "Calendar"), Tab(app: "Notes", name: "Notes"), Tab(app: "Reminders", name: "Reminders")]
let chat = [Tab(app: "Messages", name: "Messages", sub: "Weekend plans", badge: "2"), Tab(app: "FaceTime", name: "FaceTime", sub: "Recents"),
            Tab(app: "Music", name: "Music", sub: "Now playing"), Tab(app: "Podcasts", name: "Podcasts", sub: "Up Next")]

/// A window drawn at full size and scaled down, so thumbnails keep its proportions.
func thumb(_ r: CGRect, accent: UInt32) {
    let k = r.width / 640
    NSGraphicsContext.saveGraphicsState()
    let t = NSAffineTransform(); t.translateX(by: r.minX, yBy: r.minY); t.scale(by: k); t.concat()
    window(CGRect(x: 0, y: 0, width: 640, height: r.height / k), accent: accent, lights: false, radius: 14)
    NSGraphicsContext.restoreGraphicsState()
}
func render(_ name: String, _ size: CGSize, scale: CGFloat = 2, corner: CGFloat = 18, _ draw: () -> Void) {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale), bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    let cg = NSGraphicsContext(bitmapImageRep: rep)!.cgContext
    cg.translateBy(x: 0, y: size.height * scale); cg.scaleBy(x: scale, y: -scale)
    NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: true)
    rr(CGRect(origin: .zero, size: size), corner).addClip()
    draw()
    NSGraphicsContext.restoreGraphicsState()
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1] + "/\(name).png"))
}

// The installer window's background, at 1x and 2x. The icons go at y 190, x 170 and 470 (see make.sh). Finder
// draws their names in black or white with the system's appearance, so it's mid-toned to suit both.
if CommandLine.arguments.count > 2, CommandLine.arguments[2] == "dmg" {
    let size = CGSize(width: 640, height: 400)
    for (name, scale) in [("dmg-background", 1), ("dmg-background@2x", 2)] as [(String, CGFloat)] {
        render(name, size, scale: scale, corner: 0) {
            NSGradient(starting: rgb(0xC9A2DA), ending: rgb(0xA27CC0))!.draw(in: CGRect(origin: .zero, size: size), angle: 70)
            let title = "Drag Huddle into Applications"
            text(title, CGPoint(x: 320 - textW(title, 20, .semibold) / 2, y: 58), 20, .semibold, rgb(0x2A0E3D))
            let arrow = NSBezierPath()
            arrow.move(to: CGPoint(x: 278, y: 190)); arrow.line(to: CGPoint(x: 360, y: 190))
            arrow.move(to: CGPoint(x: 344, y: 174)); arrow.line(to: CGPoint(x: 361, y: 190)); arrow.line(to: CGPoint(x: 344, y: 206))
            arrow.lineWidth = 6; arrow.lineCapStyle = .round; arrow.lineJoinStyle = .round
            rgb(0xFFFFFF, 0.9).setStroke(); arrow.stroke()
            for (i, line) in ["First launch: macOS will say it can't check Huddle.", "Open System Settings → Privacy & Security and click Open Anyway."].enumerated() {
                text(line, CGPoint(x: 320 - textW(line, 12) / 2, y: 318 + CGFloat(i) * 18), 12, .regular, rgb(0x2A0E3D, 0.85))
            }
        }
    }
    exit(0)
}

let W: CGFloat = 900, H: CGFloat = 560
render("top-bar", .init(width: W, height: H)) {
    wallpaper(.init(width: W, height: H))
    let bar = CGRect(x: 60, y: 50, width: 780, height: 40)
    window(CGRect(x: 60, y: 90, width: 780, height: 430), accent: 0x0A84FF)
    topBar(bar, name: "Work", tabs: work, active: 0)
}
render("sidebar", .init(width: W, height: H)) {
    wallpaper(.init(width: W, height: H))
    let side = CGRect(x: 50, y: 50, width: 190, height: 460)
    window(CGRect(x: 240, y: 50, width: 610, height: 460), accent: 0x34C759)
    sidebar(side, name: "Chat", tabs: chat, active: 0)
}
render("mission-control", .init(width: W, height: 400)) {
    NSGradient(starting: rgb(0x3A1A4C), ending: rgb(0x12061C))!.draw(in: CGRect(x: 0, y: 0, width: W, height: 400), angle: -90)
    fill(CGRect(x: W / 2 - 0.5, y: 40, width: 1, height: 320), 0.5, rgb(0xFFFFFF, 0.2))
    text("Without Huddle: 7 windows", CGPoint(x: 225 - textW("Without Huddle: 7 windows", 15, .semibold) / 2, y: 40), 15, .semibold)
    text("With Huddle: 2 groups", CGPoint(x: 675 - textW("With Huddle: 2 groups", 15, .semibold) / 2, y: 40), 15, .semibold)
    let apps = ["Mail", "Calendar", "Notes", "Reminders", "Messages", "Music", "Podcasts"]
    let spots: [CGRect] = [CGRect(x: 30, y: 80, width: 120, height: 80), CGRect(x: 165, y: 76, width: 110, height: 88), CGRect(x: 290, y: 82, width: 130, height: 84),
                           CGRect(x: 40, y: 200, width: 130, height: 90), CGRect(x: 190, y: 205, width: 100, height: 80), CGRect(x: 305, y: 196, width: 115, height: 94),
                           CGRect(x: 160, y: 300, width: 120, height: 70)]
    for (a, r) in zip(apps, spots) {
        thumb(r, accent: 0x8E8E93)
        appIcon(a, CGRect(x: r.midX - 14, y: r.maxY - 16, width: 28, height: 28))
    }
    for (i, (name, tabs, accent)) in [("Work", work, UInt32(0x0A84FF)), ("Chat", chat.filter { apps.contains($0.app) }, UInt32(0x34C759))].enumerated() {
        let r = CGRect(x: 500 + CGFloat(i) * 205, y: 120, width: 185, height: 150)
        thumb(r, accent: accent)
        let bar = CGRect(x: r.minX, y: r.minY - 22, width: r.width, height: 20)
        glass(bar, 7)
        text(name, CGPoint(x: bar.minX + 7, y: bar.midY), 8, .bold)
        for (j, t) in tabs.enumerated() { appIcon(t.app, CGRect(x: bar.minX + 40 + CGFloat(j) * 20, y: bar.midY - 7, width: 14, height: 14)) }
        text(name, CGPoint(x: r.midX - textW(name, 12, .medium) / 2, y: r.maxY + 22), 12, .medium, rgb(0xFFFFFF, 0.85))
    }
}
