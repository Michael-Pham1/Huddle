import AppKit
import QuartzCore
import ApplicationServices
import Carbon.HIToolbox
import ServiceManagement
import UniformTypeIdentifiers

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

/// One of the sidebar's three width buttons (icons only, names, names and titles). Like everything on the
/// bar, clicking it mustn't bring the bar to the front (see `BarContent`).
final class SidebarSizeButton: NSView {
    let width: CGFloat
    var selected = false { didSet { if selected != oldValue { needsDisplay = true } } }
    var onClick: ((CGFloat) -> Void)?
    private let symbol: String
    private var hovering = false { didSet { if hovering != oldValue { needsDisplay = true } } }

    init(symbol: String, width: CGFloat, tip: String) {
        self.symbol = symbol
        self.width = width
        super.init(frame: .zero)
        toolTip = tip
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
    override func mouseDown(with event: NSEvent) { NSApp.preventWindowOrdering() }
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?(width) }
    }

    override func draw(_ dirtyRect: NSRect) {
        if selected || hovering {
            NSColor.labelColor.withAlphaComponent(selected ? 0.18 : 0.08).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: tabRadius, yRadius: tabRadius).fill()
        }
        let color: NSColor = selected ? .labelColor : .secondaryLabelColor
        let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
            .applying(.init(paletteColors: [color]))
        guard let img = NSImage(systemSymbolName: symbol, accessibilityDescription: toolTip)?.withSymbolConfiguration(config) else { return }
        let sz = img.size
        img.draw(in: NSRect(x: ((bounds.width - sz.width) / 2).rounded(), y: ((bounds.height - sz.height) / 2).rounded(),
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
