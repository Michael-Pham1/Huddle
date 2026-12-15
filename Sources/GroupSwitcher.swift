import AppKit

// MARK: - Group icons and the group switcher

/// What stands for a group in the switcher and menus: an SF Symbol you pick, or by default the first
/// letter of its name in a rounded square.
enum GroupIcon {
    /// The symbols offered in the pickers (only ones this macOS has).
    static let choices: [(symbol: String, label: String)] = [
        ("bubble.left.and.bubble.right", "Chat"), ("message", "Message"), ("envelope", "Mail"),
        ("calendar", "Calendar"), ("music.note", "Music"), ("briefcase", "Work"), ("house", "Home"),
        ("star", "Star"), ("heart", "Heart"), ("bolt", "Bolt"), ("folder", "Folder"), ("doc.text", "Document"),
        ("terminal", "Terminal"), ("chevron.left.forwardslash.chevron.right", "Code"), ("paintbrush", "Design"),
        ("book", "Book"), ("graduationcap", "School"), ("globe", "Web"), ("person.2", "People"),
        ("checklist", "Tasks"), ("gamecontroller", "Games"), ("film", "Video"), ("cart", "Shopping"),
        ("leaf", "Leaf"), ("moon", "Moon"),
    ].filter { NSImage(systemSymbolName: $0.0, accessibilityDescription: nil) != nil }

    static func letter(_ g: TabGroup) -> String {
        g.name.trimmingCharacters(in: .whitespaces).first.map { String($0).uppercased() } ?? "?"
    }

    /// Draws the icon to fit in `r`.
    static func draw(symbol: String?, letter: String, in r: NSRect, color: NSColor) {
        if let symbol, let base = NSImage(systemSymbolName: symbol, accessibilityDescription: nil),
           let img = base.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: r.height * 0.78, weight: .medium)
                .applying(.init(paletteColors: [color]))) {
            var sz = img.size
            let scale = min(1, r.width / max(sz.width, 1), r.height / max(sz.height, 1))
            sz = NSSize(width: sz.width * scale, height: sz.height * scale)
            img.draw(in: NSRect(x: (r.midX - sz.width / 2).rounded(), y: (r.midY - sz.height / 2).rounded(),
                                width: sz.width, height: sz.height))
            return
        }
        let box = r.insetBy(dx: 0.75, dy: 0.75)
        let p = NSBezierPath(roundedRect: box, xRadius: box.width * 0.28, yRadius: box.height * 0.28)
        p.lineWidth = 1.5
        color.setStroke()
        p.stroke()
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: r.height * 0.6, weight: .bold),
                                                    .foregroundColor: color]
        let s = (letter as NSString).size(withAttributes: attrs)
        (letter as NSString).draw(at: NSPoint(x: r.midX - s.width / 2, y: r.midY - s.height / 2), withAttributes: attrs)
    }

    /// For menus: a template image, so the menu tints it.
    static func image(symbol: String?, letter: String, size: CGFloat = 16) -> NSImage {
        let img = NSImage(size: NSSize(width: size, height: size), flipped: false) { r in
            draw(symbol: symbol, letter: letter, in: r, color: .black)
            return true
        }
        img.isTemplate = true
        return img
    }
    static func image(for g: TabGroup, size: CGFloat = 16) -> NSImage { image(symbol: g.symbol, letter: letter(g), size: size) }
}

/// One group in a bar's group switcher. Click to go to that group; right-click to pick its icon. The bar's
/// own group is highlighted. Like everything on the bar, clicking it mustn't bring the bar to the front.
final class GroupSwitchButton: NSView {
    weak var group: TabGroup?
    var selected = false { didSet { if selected != oldValue { needsDisplay = true } } }
    var onClick: (() -> Void)?
    var menuProvider: (() -> NSMenu)?
    private var hovering = false { didSet { if hovering != oldValue { needsDisplay = true } } }

    init(group: TabGroup) {
        self.group = group
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) {
        NSApp.preventWindowOrdering()
        if event.modifierFlags.contains(.control) { rightMouseDown(with: event) }
    }
    override func mouseUp(with event: NSEvent) {
        guard !event.modifierFlags.contains(.control), bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onClick?()
    }
    override func rightMouseDown(with event: NSEvent) {
        NSApp.preventWindowOrdering()
        // At a screen point, not tied to the bar's window (see the + button in TabBar.rebuild).
        if let m = menuProvider?() { m.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil) }
    }

    override func draw(_ dirtyRect: NSRect) {
        if selected || hovering {
            NSColor.labelColor.withAlphaComponent(selected ? 0.18 : 0.08).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: tabRadius, yRadius: tabRadius).fill()
        }
        guard let g = group else { return }
        let side = min(16, bounds.width - 8, bounds.height - 8)
        let r = NSRect(x: ((bounds.width - side) / 2).rounded(), y: ((bounds.height - side) / 2).rounded(), width: side, height: side)
        GroupIcon.draw(symbol: g.symbol, letter: GroupIcon.letter(g), in: r,
                       color: selected ? .labelColor : .secondaryLabelColor)
    }
}
