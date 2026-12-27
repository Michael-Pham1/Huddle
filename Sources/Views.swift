import AppKit

/// The bar's background when it's a solid color (Tab Bar → Tab Background → Color…).
final class SolidBackground: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
    }
    required init?(coder: NSCoder) { fatalError() }
}

// MARK: - Menu helpers

func popUpBarMenu(_ menu: NSMenu, at point: NSPoint) {
    var anchor = point
    if let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) {
        // AppKit can offset detached menus by the adjacent display's width near a display seam.
        let inset = screen.visibleFrame.insetBy(dx: 16, dy: 16)
        anchor.x = min(max(anchor.x, inset.minX), inset.maxX)
        anchor.y = min(max(anchor.y, inset.minY), inset.maxY)
    }
    // A menu attached to the panel raises it as the menu opens, causing a flicker.
    menu.popUp(positioning: nil, at: anchor, in: nil)
}

final class ActionItem: NSMenuItem {
    private let handler: () -> Void
    init(_ title: String, image: NSImage? = nil, state: NSControl.StateValue = .off, _ handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
        self.image = image
        self.state = state
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func fire() { handler() }
}

/// A row that shows or hides the menu items below it, in place: a click toggles them and the menu stays open,
/// like "Other Networks" in the Wi-Fi menu. An ordinary item always closes its menu, so this one has a view.
/// Starts collapsed. Add `items` to the menu right after it.
final class DisclosureItem: NSMenuItem {
    private let items: [NSMenuItem]
    private(set) var expanded = false

    init(_ title: String, image: NSImage, items: [NSMenuItem]) {
        self.items = items
        super.init(title: title, action: #selector(toggle), keyEquivalent: "")   // without an action it'd be disabled
        target = self
        self.image = image
        for item in items {
            item.isHidden = true
            item.indentationLevel = 1
        }
        view = DisclosureRow(title: title, icon: image)
    }
    required init(coder: NSCoder) { fatalError() }

    @objc func toggle() {
        expanded.toggle()
        for item in items { item.isHidden = !expanded }
        view?.needsDisplay = true
    }
}

/// Draws a `DisclosureItem` like the ordinary items around it, with a chevron at the trailing edge.
private final class DisclosureRow: NSView {
    // AppKit doesn't share its menu metrics; these match an ordinary item with a 16 pt image.
    private static let height: CGFloat = if #available(macOS 26, *) { 24 } else { 22 }
    private static let highlightRadius: CGFloat = if #available(macOS 26, *) { 8 } else { 4 }
    private static let margin: CGFloat = if #available(macOS 26, *) { 16 } else { 14 }
    private static let iconSide: CGFloat = 16
    private static let titleX = margin + iconSide + 6
    private static let chevronWidth: CGFloat = 12
    private static let chevronGap: CGFloat = 12
    /// A longer name is cut off, unless other items make the menu wider.
    private static let maxWidth: CGFloat = 320
    private static let font = NSFont.menuFont(ofSize: 0)

    private let title: String
    private let icon: NSImage
    private var item: DisclosureItem? { enclosingMenuItem as? DisclosureItem }

    init(title: String, icon: NSImage) {
        self.title = title
        self.icon = icon
        let text = ceil((title as NSString).size(withAttributes: [.font: Self.font]).width)
        let width = Self.titleX + text + Self.chevronGap + Self.chevronWidth + Self.margin
        super.init(frame: NSRect(x: 0, y: 0, width: min(width, Self.maxWidth), height: Self.height))
        autoresizingMask = .width   // follows the menu's width
        setAccessibilityElement(true)
        setAccessibilityRole(.disclosureTriangle)
        setAccessibilityLabel(title)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { toggle() }
    }

    private func toggle() {
        item?.toggle()
        NSAccessibility.post(element: self, notification: .valueChanged)
    }

    override func accessibilityValue() -> Any? { item?.expanded == true ? 1 : 0 }
    override func isAccessibilityExpanded() -> Bool { item?.expanded == true }
    override func accessibilityPerformPress() -> Bool { toggle(); return true }

    override func draw(_ dirtyRect: NSRect) {
        let highlighted = item?.isHighlighted == true
        if highlighted {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 0), xRadius: Self.highlightRadius, yRadius: Self.highlightRadius).fill()
        }
        let color: NSColor = highlighted ? .selectedMenuItemTextColor : .labelColor
        drawTemplate(icon, in: NSRect(x: Self.margin, y: (bounds.height - Self.iconSide) / 2, width: Self.iconSide, height: Self.iconSide), color: color)

        let chevron = NSRect(x: bounds.width - Self.margin - Self.chevronWidth, y: 0, width: Self.chevronWidth, height: bounds.height)
        if let symbol = NSImage(systemSymbolName: item?.expanded == true ? "chevron.down" : "chevron.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold)) {
            let size = symbol.size
            drawTemplate(symbol, in: NSRect(x: chevron.midX - size.width / 2, y: chevron.midY - size.height / 2,
                                            width: size.width, height: size.height),
                         color: highlighted ? color : .secondaryLabelColor)
        }

        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let lineHeight = ceil(Self.font.ascender - Self.font.descender)
        let width = max(0, chevron.minX - Self.chevronGap - Self.titleX)
        (title as NSString).draw(in: NSRect(x: Self.titleX, y: ((bounds.height - lineHeight) / 2).rounded(), width: width, height: lineHeight),
                                 withAttributes: [.font: Self.font, .foregroundColor: color, .paragraphStyle: style])
    }

    /// Draws `image`'s shape in `color`, as a menu does with a template image.
    private func drawTemplate(_ image: NSImage, in rect: NSRect, color: NSColor) {
        NSImage(size: rect.size, flipped: false) { r in
            image.draw(in: r)
            color.set()
            r.fill(using: .sourceIn)
            return true
        }.draw(in: rect)
    }
}

func disabledItem(_ title: String) -> NSMenuItem {
    let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
    i.isEnabled = false
    return i
}

func submenuItem(_ title: String, _ menu: NSMenu) -> NSMenuItem {
    let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
    i.submenu = menu
    return i
}

// MARK: - Small views

/// A rounded rectangle filled with a color that adapts to light/dark mode.
final class FillView: NSView {
    var color: NSColor = .clear { didSet { needsDisplay = true } }
    var borderColor: NSColor? { didSet { needsDisplay = true } }
    var radius: CGFloat = 6 { didSet { needsDisplay = true } }
    var borderWidth: CGFloat = 1.5 { didSet { needsDisplay = true } }
    override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true }
    required init?(coder: NSCoder) { fatalError() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }   // decoration only; clicks go to what's under it
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = color.cgColor
        layer?.cornerRadius = radius
        layer?.borderColor = borderColor?.cgColor
        layer?.borderWidth = borderColor == nil ? 0 : borderWidth
    }
}

/// A small pill over a tab icon.
final class BadgeView: NSView {
    var text = "" { didSet { if text != oldValue { needsDisplay = true } } }
    var fillColor: NSColor = .systemRed
    static let font = NSFont.systemFont(ofSize: 9, weight: .bold)
    var size: NSSize {
        if text.isEmpty { return NSSize(width: 8, height: 8) }
        let w = (text as NSString).size(withAttributes: [.font: Self.font]).width
        return NSSize(width: max(14, w + 8), height: 14)
    }
    override func draw(_ dirtyRect: NSRect) {
        fillColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
        guard !text.isEmpty else { return }
        let attrs: [NSAttributedString.Key: Any] = [.font: Self.font, .foregroundColor: NSColor.white]
        let s = (text as NSString).size(withAttributes: attrs)
        (text as NSString).draw(at: NSPoint(x: bounds.midX - s.width / 2, y: bounds.midY - s.height / 2), withAttributes: attrs)
    }
}

final class FlippedView: NSView { override var isFlipped: Bool { true } }

/// A small button on the bar that draws an icon over a rounded fill (stronger when selected, faint on hover):
/// the sidebar's width buttons and the group switcher. In a sidebar with names showing it's a row with its
/// label beside the icon, lined up with the tab rows. Subclasses draw the icon. Like everything on the bar,
/// clicking it mustn't bring the bar to the front (see `BarContent`).
class BarIconButton: NSView {
    enum Style: Equatable {
        /// Just the icon, centred: the top bar and the icons-only strip.
        case icon
        /// Icon and label. `iconStrip` > 0 (expanded on hover): the icon stays centred in the strip's column
        /// and the label starts just past it, like `TabView`'s rows; 0: where a wide sidebar's rows have them.
        case row(iconStrip: CGFloat)
    }
    var style = Style.icon { didSet { if style != oldValue { needsDisplay = true } } }
    var label = "" { didSet { if label != oldValue { needsDisplay = true } } }
    var selected = false { didSet { if selected != oldValue { needsDisplay = true } } }
    var onClick: (() -> Void)?
    private var hovering = false { didSet { if hovering != oldValue { needsDisplay = true } } }

    private static let labelFont = NSFont.systemFont(ofSize: 11)
    private static let labelHeight = ceil(labelFont.ascender - labelFont.descender + labelFont.leading)
    private static let labelStyle: NSParagraphStyle = {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byTruncatingTail
        return p
    }()

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) { NSApp.preventWindowOrdering() }
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }

    /// Draws the icon to fit in `r` (a square of at most 16 pt).
    func drawIcon(in r: NSRect, color: NSColor) {}

    override func draw(_ dirtyRect: NSRect) {
        if selected || hovering {
            NSColor.labelColor.withAlphaComponent(selected ? 0.18 : 0.08).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: tabRadius, yRadius: tabRadius).fill()
        }
        let color: NSColor = selected ? .labelColor : .secondaryLabelColor
        let side = max(0, min(16, bounds.width - 8, bounds.height - 8))
        let y = ((bounds.height - side) / 2).rounded()
        guard case .row(let strip) = style else {
            drawIcon(in: NSRect(x: ((bounds.width - side) / 2).rounded(), y: y, width: side, height: side), color: color)
            return
        }
        // The same spots as "Add Window" in `TabView`: the icon centred in the strip's column, or in a 26 pt
        // slot 8 pt in; the label 4 pt past the column, or 8 pt past the slot.
        let iconMid = strip > 0 ? strip / 2 : 8 + 13
        drawIcon(in: NSRect(x: (iconMid - side / 2).rounded(), y: y, width: side, height: side), color: color)
        let x = strip > 0 ? strip + 4 : 8 + 26 + 8
        let lh = Self.labelHeight
        (label as NSString).draw(in: NSRect(x: x, y: ((bounds.height - lh) / 2).rounded(), width: max(0, bounds.width - x - 8), height: lh),
                                 withAttributes: [.font: Self.labelFont, .foregroundColor: color, .paragraphStyle: Self.labelStyle])
    }
}

/// One of the sidebar's two width buttons: Compact (icons only) or Wide (names and window titles).
final class SidebarSizeButton: BarIconButton {
    let width: CGFloat
    private let symbol: String

    init(symbol: String, width: CGFloat, label: String, tip: String) {
        self.symbol = symbol
        self.width = width
        super.init(frame: .zero)
        self.label = label
        toolTip = tip
    }
    required init?(coder: NSCoder) { fatalError() }

    override func drawIcon(in r: NSRect, color: NSColor) {
        let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
            .applying(.init(paletteColors: [color]))
        guard let img = NSImage(systemSymbolName: symbol, accessibilityDescription: toolTip)?.withSymbolConfiguration(config) else { return }
        let sz = img.size
        img.draw(in: NSRect(x: (r.midX - sz.width / 2).rounded(), y: (r.midY - sz.height / 2).rounded(),
                            width: sz.width, height: sz.height))
    }
}

/// The in-place group name field and its field editor: like everything on the bar, clicking them mustn't
/// bring the bar in front of the app window (see `BarContent`).
final class BarTextField: NSTextField {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { true }
    override func mouseDown(with event: NSEvent) { NSApp.preventWindowOrdering(); super.mouseDown(with: event) }
}
final class BarFieldEditor: NSTextView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { true }
    override func mouseDown(with event: NSEvent) { NSApp.preventWindowOrdering(); super.mouseDown(with: event) }
}

/// The icons-only sidebar's strip: reports the pointer entering or moving over it (to expand the sidebar)
/// without taking any clicks.
final class HoverZone: NSView {
    var onHover: (() -> Void)?
    var onExit: (() -> Void)?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { onHover?() }
    override func mouseMoved(with event: NSEvent) { onHover?() }
    override func mouseExited(with event: NSEvent) { onExit?() }
}

/// Clicking a window normally brings it to the front. For the tab bar that would put its corner-fill
/// strip over the top of the app window until the next refresh (a flicker just below the tabs), so
/// every view on the bar asks AppKit not to reorder the bar when clicked.
final class BarContent: NSView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { true }
    override func mouseDown(with event: NSEvent) { NSApp.preventWindowOrdering() }
}

/// The split's two buttons, swap sides and unsplit, in one small pill on the seam between the pair's tabs
/// (see TabBar.updatePill). Drawn like the tabs' × and ↗; its background follows Tab Background.
final class SeamPill: NSView {
    static let size = NSSize(width: 36, height: 18)   // 1 pt around the buttons: stays inside the pair's outline
    var onSwap: (() -> Void)?
    var onUnsplit: (() -> Void)?
    /// The pointer left the pill: the bar decides whether it stays up.
    var onExit: (() -> Void)?
    /// In a sidebar the rows are stacked, so swap points up and down.
    var vertical = false { didSet { if vertical != oldValue { face.needsDisplay = true } } }
    private var hovered: Int? { didSet { if hovered != oldValue { face.needsDisplay = true } } }
    private var background: NSView?
    private let face = Face()

    private static let unsplitImage = NSImage(systemSymbolName: "rectangle.split.2x1.slash", accessibilityDescription: "Unsplit")
        ?? NSImage(systemSymbolName: "rectangle", accessibilityDescription: "Unsplit")
    private static let swapImages = (h: NSImage(systemSymbolName: "arrow.left.arrow.right", accessibilityDescription: "Swap Sides"),
                                     v: NSImage(systemSymbolName: "arrow.up.arrow.down", accessibilityDescription: "Swap Sides"))

    init() {
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        face.pill = self
        face.frame = bounds
        applyBackground()
        addToolTip(buttonRect(0), owner: "Swap Sides" as NSString, userData: nil)
        addToolTip(buttonRect(1), owner: "Unsplit" as NSString, userData: nil)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self))
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Glass or the bar's solid color, like the bar (Prefs.background).
    func applyBackground() {
        background?.removeFromSuperview()
        let b = TabBar.makeBackground(face, radius: Self.size.height / 2)
        b.frame = bounds
        addSubview(b)
        background = b
    }

    private func buttonRect(_ i: Int) -> NSRect { NSRect(x: 1 + CGFloat(i) * 18, y: 1, width: 16, height: 16) }
    private func button(at windowPoint: NSPoint) -> Int? {
        let p = convert(windowPoint, from: nil)
        return (0..<2).first { buttonRect($0).insetBy(dx: -1, dy: -1).contains(p) }
    }

    final class Face: NSView {
        weak var pill: SeamPill?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ dirtyRect: NSRect) {
            guard let pill else { return }
            NSColor.labelColor.withAlphaComponent(0.18).setStroke()
            let edge = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: bounds.height / 2 - 0.5, yRadius: bounds.height / 2 - 0.5)
            edge.lineWidth = 1
            edge.stroke()
            let images = [pill.vertical ? SeamPill.swapImages.v : SeamPill.swapImages.h, SeamPill.unsplitImage]
            for (i, symbol) in images.enumerated() {
                guard let symbol else { continue }
                let r = pill.buttonRect(i)
                let over = pill.hovered == i
                if over {
                    NSColor.labelColor.withAlphaComponent(0.15).setFill()
                    NSBezierPath(ovalIn: r).fill()
                }
                let color: NSColor = over ? .labelColor : .secondaryLabelColor
                let img = symbol.withSymbolConfiguration(TabView.symbolSize.applying(.init(paletteColors: [color]))) ?? symbol
                let s = img.size
                img.draw(in: NSRect(x: r.midX - s.width / 2, y: r.midY - s.height / 2, width: s.width, height: s.height))
            }
        }
    }

    // Like every view on the bar, a click mustn't bring the bar in front of the app window (see BarContent).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { !isHidden && frame.contains(point) ? self : nil }
    override func mouseMoved(with event: NSEvent) { hovered = button(at: event.locationInWindow) }
    override func mouseEntered(with event: NSEvent) { hovered = button(at: event.locationInWindow) }
    override func mouseExited(with event: NSEvent) { hovered = nil; onExit?() }
    override func mouseDown(with event: NSEvent) {
        NSApp.preventWindowOrdering()
        guard let window, let start = button(at: event.locationInWindow) else { return }
        var last = event.locationInWindow
        while let e = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            last = e.locationInWindow
            if e.type == .leftMouseUp { break }
        }
        guard button(at: last) == start else { return }
        if start == 0 { onSwap?() } else { onUnsplit?() }
    }
    override func rightMouseDown(with event: NSEvent) { NSApp.preventWindowOrdering() }
}
