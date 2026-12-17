import AppKit
import QuartzCore
import ApplicationServices
import Carbon.HIToolbox
import ServiceManagement
import UniformTypeIdentifiers

// MARK: - Tab view

final class TabView: NSView, NSViewToolTipOwner {
    enum Kind { case tab, name, add }
    /// Everything about a tab that can change while it's on the bar. The bar updates tabs in place
    /// with this instead of rebuilding them, so a badge or app-state change doesn't cancel a hover.
    struct State: Equatable {
        var title: String
        var subtitle: String?          // sidebar rows: the window's title, on a second line
        var dimmed = false
        var opening = false            // shows a spinner in place of the icon
        var badge: String?
        var iconNumber: Int?
        var tooltip: String?
        var canCloseWindow = false
    }
    let kind: Kind
    let tabID: UUID?                 // the window tab it shows
    /// A row in a sidebar (icon, name over the window's title) instead of a tab on the top bar.
    let vertical: Bool
    var onClick: (() -> Void)?
    var onOptionClick: (() -> Void)?       // ⌥-click: split view
    var onRemove: (() -> Void)?
    var onCloseWindow: (() -> Void)?
    var menuProvider: (() -> NSMenu)?
    var onDragBegan: ((TabView, NSPoint) -> Void)?
    var onDragMoved: ((TabView, NSPoint) -> Void)?
    var onDragEnded: ((TabView, NSPoint) -> Void)?

    var active = false { didSet { if active != oldValue { styleLabel(); needsDisplay = true } } }
    /// The other side of the split that's showing: on screen, but not the focused app.
    var shown = false { didSet { if shown != oldValue { styleLabel(); needsDisplay = true } } }
    /// Sidebar rows: room for the window's title under the name (see `sidebarMinTitles`).
    var showsSubtitle = true {
        didSet { if showsSubtitle != oldValue { needsLayout = true } }
    }
    /// Sidebar expanded on hover: the icon keeps the size and spot it has in the icons-only strip (this
    /// wide), and the name follows it, so the row only grows sideways. 0 = normal layout.
    var iconStrip: CGFloat = 0 { didSet { if iconStrip != oldValue { needsLayout = true } } }
    var iconOnly = false {
        didSet {
            guard iconOnly != oldValue else { return }
            label.isHidden = iconOnly
            // Rows get buttons only with names showing: drop them for icons, and start the delay over when
            // a row under a resting pointer gets its name (the sidebar expanding on hover, or a resize).
            if iconOnly { buttonTimer?.invalidate(); buttonTimer = nil; buttonsShown = false; hoveredButton = nil }
            else if hovering { hoverBegan() }
            needsLayout = true
            needsDisplay = true
        }
    }
    private(set) var state: State
    /// The pointer is on the tab, or its hover buttons show (or stop showing). The bar puts the split's
    /// seam pill up from this (see TabBar.updatePill).
    var onHoverChange: (() -> Void)?
    private(set) var hovering = false { didSet { if hovering != oldValue { needsDisplay = true; onHoverChange?() } } }
    /// The hover buttons appear only after the pointer has rested on the tab this long, so passing over
    /// a tab can't remove or close anything by accident.
    private static let buttonDelay: TimeInterval = 0.75
    private var buttonTimer: Timer?
    // The label makes room for the buttons only while they show, so tabs show more of the name otherwise.
    private(set) var buttonsShown = false {
        didSet { if buttonsShown != oldValue { needsDisplay = true; needsLayout = true; onHoverChange?() } }
    }
    private var hoveredButton: Int? { didSet { if hoveredButton != oldValue { needsDisplay = true } } }
    private let label = NSTextField(labelWithString: "")
    private let subLabel = NSTextField(labelWithString: "")
    private let iconView = NSImageView()
    private let badgeView = BadgeView()
    private var numberBadge: BadgeView?
    private var spinner: NSProgressIndicator?
    private var tips: [NSView.ToolTipTag: String] = [:]

    private struct HoverButton { let image: NSImage?; let tip: String; let action: () -> Void }
    private static let closeImage = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close window")
    private static let removeImage = NSImage(systemSymbolName: "arrow.up.right.square", accessibilityDescription: "Remove from group")   // pop it out of the group
    /// Size and weight for the button symbols. Combined with the color in draw(): a configuration
    /// with only a color would replace this one, and the symbols would draw at the default size.
    static let symbolSize = NSImage.SymbolConfiguration(pointSize: 8, weight: .bold)
    /// Left to right (the owner's order): close window, remove from group.
    private var buttons: [HoverButton] {
        guard kind == .tab, !iconOnly else { return [] }
        var b: [HoverButton] = []
        if state.canCloseWindow, let onCloseWindow {
            b.append(HoverButton(image: Self.closeImage, tip: "Close Window", action: onCloseWindow))
        }
        if let onRemove { b.append(HoverButton(image: Self.removeImage, tip: "Remove from Group (keeps it open)", action: onRemove)) }
        return b
    }
    private func buttonRect(_ i: Int, of n: Int) -> NSRect {
        NSRect(x: bounds.width - 21 - CGFloat(n - 1 - i) * 18, y: (bounds.height - 16) / 2, width: 16, height: 16)
    }
    /// The middle of the two buttons' column, from a tab's right edge (the split's seam pill lines up with it).
    static let buttonColumnInset: CGFloat = 21 + 18 - (18 + 16) / 2
    /// The hover button under a point in window coordinates.
    private func button(at windowPoint: NSPoint) -> Int? {
        let p = convert(windowPoint, from: nil)
        let n = buttons.count
        return (0..<n).first { buttonRect($0, of: n).insetBy(dx: -1, dy: -3).contains(p) }
    }

    /// Width that fits the whole title (used for the group-name label).
    var fittingWidth: CGFloat { label.intrinsicContentSize.width + 20 }

    init(kind: Kind, tabID: UUID? = nil, icon: NSImage? = nil, vertical: Bool = false, state: State) {
        self.kind = kind
        self.tabID = tabID
        self.vertical = vertical
        self.state = state
        super.init(frame: .zero)
        if let icon {
            iconView.image = icon
            iconView.imageScaling = .scaleProportionallyUpOrDown     // the 16 pt app icons draw at 20 pt in a sidebar
            iconView.contentTintColor = .secondaryLabelColor          // only affects symbols (the Add Window row's +)
            addSubview(iconView)
        }
        if kind == .tab {
            badgeView.isHidden = true
            addSubview(badgeView)
            subLabel.lineBreakMode = .byTruncatingTail
            subLabel.isHidden = true
            addSubview(subLabel)
        }
        label.lineBreakMode = .byTruncatingTail
        label.alignment = kind == .tab || vertical ? .left : .center
        addSubview(label)
        render()
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self))
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Updates the tab in place. Hover, the shown buttons and any click in progress carry on.
    func apply(_ s: State) {
        guard s != state else { return }
        state = s
        render()
    }

    private func render() {
        if label.stringValue != state.title { label.stringValue = state.title }
        if subLabel.stringValue != (state.subtitle ?? "") { subLabel.stringValue = state.subtitle ?? "" }
        iconView.alphaValue = state.dimmed ? 0.45 : 1
        iconView.isHidden = state.opening
        if state.opening, spinner == nil {       // a spinner in place of the icon while the app opens
            let s = NSProgressIndicator()
            s.style = .spinning
            s.controlSize = .small
            s.isIndeterminate = true
            s.startAnimation(nil)
            addSubview(s)
            spinner = s
        } else if !state.opening, let s = spinner {
            s.stopAnimation(nil)
            s.removeFromSuperview()
            spinner = nil
        }
        if kind == .tab {
            badgeView.isHidden = state.badge == nil
            badgeView.text = state.badge ?? ""
        }
        styleLabel()
        // The buttons on offer can change (e.g. the app quit), so the one under the pointer can too.
        if buttonsShown, let w = window { hoveredButton = button(at: w.mouseLocationOutsideOfEventStream) }
        needsLayout = true
        needsDisplay = true
    }

    private func styleLabel() {
        let size: CGFloat = 12
        switch kind {
        case .tab:
            label.font = .systemFont(ofSize: size, weight: active ? .semibold : .regular)
            label.textColor = state.dimmed ? .tertiaryLabelColor : (active || shown ? .labelColor : .secondaryLabelColor)
            subLabel.font = .systemFont(ofSize: 10.5)
            subLabel.textColor = state.dimmed ? .tertiaryLabelColor : .secondaryLabelColor
        case .name:
            label.font = .systemFont(ofSize: size, weight: .bold)
            label.textColor = .labelColor
        case .add:
            label.font = vertical ? .systemFont(ofSize: size) : .systemFont(ofSize: size + 4, weight: .light)
            label.textColor = .secondaryLabelColor
        }
    }

    override func layout() {
        super.layout()
        defer { updateToolTips() }
        let h = bounds.height
        let lh = label.intrinsicContentSize.height
        guard kind == .tab else {
            if vertical && kind == .add {
                // "+ Add Window", lined up with the rows' icons and names. Icons only: just the +.
                // The + stays small, centred where the rows' (bigger) icons sit, so "Add Window" lines up with
                // the app names.
                let s: CGFloat = 20, slot: CGFloat = 26
                let strip = iconStrip > 0 && !iconOnly
                iconView.frame = NSRect(x: iconOnly ? (bounds.width - s) / 2 : strip ? (iconStrip - s) / 2 : 8 + (slot - s) / 2,
                                        y: (h - s) / 2, width: s, height: s)
                let x = strip ? iconStrip + 4 : 8 + slot + 8
                label.frame = NSRect(x: x, y: (h - lh) / 2, width: max(0, bounds.width - x - 8), height: lh)
            } else if vertical {
                label.frame = NSRect(x: 8, y: (h - lh) / 2, width: max(0, bounds.width - 16), height: lh)
            } else {
                label.frame = NSRect(x: 0, y: (h - lh) / 2, width: bounds.width, height: lh)
            }
            return
        }
        // Sidebar rows: a 26 pt icon next to the name. Icons only: the icon fills most of the row
        // (≈38 × 40), not just the middle.
        let strip = vertical && iconStrip > 0 && !iconOnly
        let s: CGFloat = vertical ? (iconOnly ? min(bounds.width, h) - 10
                                   : strip ? min(iconStrip, h) - 10 : 26) : (h >= 22 ? 16 : 14)
        subLabel.isHidden = true
        if iconOnly {
            iconView.frame = NSRect(x: (bounds.width - s) / 2, y: (h - s) / 2, width: s, height: s)
        } else {
            let ix: CGFloat = strip ? (iconStrip - s) / 2 : vertical ? 8 : 10
            iconView.frame = NSRect(x: ix, y: (h - s) / 2, width: s, height: s)
            let x = strip ? iconStrip + 4 : ix + s + (vertical ? 8 : 6)
            let n = buttons.count
            // Expanded on hover: the buttons have their own column, so the name and title never shift or
            // get covered when they appear.
            let reserve: CGFloat = strip ? tabButtonColumn : buttonsShown && n > 0 ? CGFloat(n) * 18 + 6 : 8
            let w = max(0, bounds.width - x - reserve)
            if vertical, showsSubtitle, let sub = state.subtitle, !sub.isEmpty {
                // Name over the window's title, the pair centred in the row (rows are always this tall,
                // so nothing shifts when a title comes or goes).
                let sh = subLabel.intrinsicContentSize.height
                let top = (h + lh + sh) / 2
                label.frame = NSRect(x: x, y: top - lh, width: w, height: lh)
                subLabel.frame = NSRect(x: x, y: top - lh - sh, width: w, height: sh)
                subLabel.isHidden = false
            } else {
                label.frame = NSRect(x: x, y: (h - lh) / 2, width: w, height: lh)
            }
        }
        spinner?.frame = iconView.frame
        // The number uses the lower-left corner. The unread badge uses the upper-right.
        if iconOnly, !state.opening, let number = state.iconNumber {
            let badge = numberBadge ?? BadgeView()
            if numberBadge == nil {
                badge.fillColor = .darkGray
                numberBadge = badge
                addSubview(badge)
            }
            badge.text = String(number)
            badge.frame = NSRect(origin: NSPoint(x: iconView.frame.minX - 2, y: iconView.frame.minY - 2),
                                 size: badge.size)
            badge.isHidden = false
        } else {
            numberBadge?.isHidden = true
        }
        // Badge sits on the icon's top-right corner, like on the Dock.
        let b = badgeView.size
        badgeView.frame = NSRect(x: iconView.frame.maxX - (b.width < 10 ? 5 : 8),
                                 y: iconView.frame.maxY - b.height + (b.height < 10 ? 2 : 5),
                                 width: b.width, height: b.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        // The active tab's fill is the bar's sliding highlight; tabs only draw a hover fill.
        if hovering && !active && !shown {
            NSColor.labelColor.withAlphaComponent(0.07).setFill()
            let r = vertical && kind != .name ? bounds.insetBy(dx: TabBar.rowFillInset.width, dy: TabBar.rowFillInset.height) : bounds
            NSBezierPath(roundedRect: r, xRadius: tabRadius, yRadius: tabRadius).fill()
        }
        guard buttonsShown else { return }
        let b = buttons
        for (i, button) in b.enumerated() {
            guard let symbol = button.image else { continue }
            let r = buttonRect(i, of: b.count)
            let over = hoveredButton == i
            if over {
                NSColor.labelColor.withAlphaComponent(0.15).setFill()
                NSBezierPath(ovalIn: r).fill()
            }
            let color: NSColor = over ? .labelColor : .secondaryLabelColor
            let img = symbol.withSymbolConfiguration(Self.symbolSize.applying(.init(paletteColors: [color]))) ?? symbol
            let s = img.size
            img.draw(in: NSRect(x: r.midX - s.width / 2, y: r.midY - s.height / 2, width: s.width, height: s.height))
        }
    }

    /// One tooltip per hover button (while they show), plus the tab's own tooltip on the rest of it.
    private func updateToolTips() {
        removeAllToolTips()
        tips = [:]
        let b = buttonsShown ? buttons : []
        var rest = bounds
        if !b.isEmpty {
            rest.size.width = max(0, buttonRect(0, of: b.count).minX - 2)
            for (i, button) in b.enumerated() { tips[addToolTip(buttonRect(i, of: b.count), owner: self, userData: nil)] = button.tip }
        }
        if let t = state.tooltip { tips[addToolTip(rest, owner: self, userData: nil)] = t }
    }
    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        tips[tag] ?? ""
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    // Keep the bar from jumping in front of the app window when clicked (see BarContent).
    // Clicks on the label, icon or badge count as clicks on the tab, so this view decides.
    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func mouseEntered(with event: NSEvent) { hoverBegan() }
    override func mouseMoved(with event: NSEvent) {
        hoverBegan()
        hoveredButton = buttonsShown ? button(at: event.locationInWindow) : nil
    }
    override func mouseExited(with event: NSEvent) { hoverEnded() }

    private func hoverBegan() {
        hovering = true
        guard !buttonsPinned, !buttonsShown, buttonTimer == nil, !buttons.isEmpty else { return }
        let t = Timer(timeInterval: Self.buttonDelay, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.buttonTimer = nil
            guard self.hovering, let w = self.window else { return }
            self.buttonsShown = true
            self.hoveredButton = self.button(at: w.mouseLocationOutsideOfEventStream)
        }
        RunLoop.main.add(t, forMode: .common)
        buttonTimer = t
    }
    /// The sidebar is expanded on hover: every row shows its buttons, with no delay (you already rested
    /// on the strip to expand it), in their own column.
    var buttonsPinned = false {
        didSet {
            guard buttonsPinned != oldValue else { return }
            buttonTimer?.invalidate()
            buttonTimer = nil
            buttonsShown = buttonsPinned
            hoveredButton = buttonsPinned && hovering ? window.flatMap { button(at: $0.mouseLocationOutsideOfEventStream) } : nil
        }
    }
    private func hoverEnded() {
        buttonTimer?.invalidate()
        buttonTimer = nil
        hovering = false
        if !buttonsPinned { buttonsShown = false }
        hoveredButton = nil
    }

    /// Click, click a hover button, or drag (to reorder / drag off the bar).
    override func mouseDown(with event: NSEvent) {
        NSApp.preventWindowOrdering()
        if event.modifierFlags.contains(.control) { rightMouseDown(with: event); return }
        guard let window else { return }
        let start = event.locationInWindow
        // Buttons only count once they're showing (after the hover delay).
        let startButton = buttonsShown ? button(at: start) : nil
        var last = start
        var dragging = false
        tracking: while let e = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            last = e.locationInWindow
            guard e.type == .leftMouseDragged else { break tracking }
            if !dragging, onDragBegan != nil, startButton == nil, hypot(last.x - start.x, last.y - start.y) > 4 {
                dragging = true
                hoverEnded()
                onDragBegan?(self, start)
            }
            if dragging { onDragMoved?(self, last) }
        }
        if dragging { onDragEnded?(self, last) }
        else if let i = startButton { let b = buttons; if button(at: last) == i, b.indices.contains(i) { b[i].action() } }
        else if bounds.contains(convert(last, from: nil)) {
            if event.modifierFlags.contains(.option), let o = onOptionClick { o() } else { onClick?() }
        }
    }
    override func rightMouseDown(with event: NSEvent) {
        NSApp.preventWindowOrdering()
        let point = NSEvent.mouseLocation
        if let m = menuProvider?() { popUpBarMenu(m, at: point) }
    }
}
