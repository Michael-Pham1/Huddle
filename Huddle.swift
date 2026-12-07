// Huddle — group windows from different apps into one tabbed window.
//
// How it works: every group has one frame. The active tab's app window is moved into
// that frame and a tab bar is drawn on top of it; the group's other apps are hidden
// (like ⌘H). Hidden apps don't appear in Mission Control, so each group shows up as a
// single window there.

import AppKit
import QuartzCore
import ApplicationServices
import Carbon.HIToolbox
import ServiceManagement
import UniformTypeIdentifiers

@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

@_silgen_name("CGSMainConnectionID") func CGSMainConnectionID() -> Int32
@_silgen_name("CGSGetActiveSpace") func CGSGetActiveSpace(_ cid: Int32) -> UInt64
@_silgen_name("CGSCopySpacesForWindows") func CGSCopySpacesForWindows(_ cid: Int32, _ mask: Int32, _ wids: CFArray) -> CFArray?
@_silgen_name("CGSMoveWindowsToManagedSpace") func CGSMoveWindowsToManagedSpace(_ cid: Int32, _ wids: CFArray, _ space: UInt64)

// MARK: - Preferences & layout

enum BarStyle: String { case standard, compact }

enum Prefs {
    static var style: BarStyle {
        get { BarStyle(rawValue: UserDefaults.standard.string(forKey: "barStyle") ?? "") ?? .standard }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "barStyle") }
    }
    /// The bar floats over the window's top edge and only shows when the pointer touches it.
    static var autoHide: Bool {
        get { UserDefaults.standard.bool(forKey: "autoHide") }
        set { UserDefaults.standard.set(newValue, forKey: "autoHide") }
    }
    /// The active-tab highlight slides to the new tab (on by default).
    static var animateTabs: Bool {
        get { UserDefaults.standard.object(forKey: "animateTabs") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "animateTabs") }
    }
}

/// Height of the tab strip.
var barHeight: CGFloat { Prefs.style == .compact ? 24 : 30 }
/// Space kept free above each group window for the tab strip (none when it auto-hides over the window).
var reservedSpace: CGFloat { Prefs.autoHide ? 0 : barHeight }
/// How far the bar extends down *behind* the app window, filling in its rounded top corners.
var cornerFill: CGFloat { Prefs.autoHide ? 0 : 40 }

/// Spaces (virtual desktops). The bar is pinned to the same Space as its group's window
/// so it slides in and out with it when you switch Spaces.
enum Spaces {
    static let cid = CGSMainConnectionID()
    static var active: UInt64 { CGSGetActiveSpace(cid) }
    static func of(_ wid: Int) -> UInt64? {
        (CGSCopySpacesForWindows(cid, 0x7, [wid] as CFArray) as? [UInt64])?.first
    }
    static func move(_ wid: Int, to space: UInt64) { CGSMoveWindowsToManagedSpace(cid, [wid] as CFArray, space) }
}

// MARK: - Accessibility helpers

enum AX {
    static func copy(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
    }
    static func element(_ el: AXUIElement, _ name: String) -> AXUIElement? {
        guard let v = copy(el, name), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }
    static func string(_ el: AXUIElement, _ name: String) -> String? { copy(el, name) as? String }
    static func bool(_ el: AXUIElement, _ name: String) -> Bool { (copy(el, name) as? Bool) ?? false }
    static func elements(_ el: AXUIElement, _ name: String) -> [AXUIElement] {
        guard let arr = copy(el, name) as? [AnyObject] else { return [] }
        return arr.compactMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
    }
    static func windows(pid: pid_t) -> [AXUIElement] { elements(AXUIElementCreateApplication(pid), kAXWindowsAttribute) }

    static func isUsable(_ w: AXUIElement) -> Bool {
        guard string(w, kAXRoleAttribute) == kAXWindowRole, !bool(w, kAXMinimizedAttribute) else { return false }
        let sub = string(w, kAXSubroleAttribute)
        return sub == nil || sub == kAXStandardWindowSubrole
    }
    private static func isAnyWindow(_ w: AXUIElement) -> Bool {
        string(w, kAXRoleAttribute) == kAXWindowRole && !bool(w, kAXMinimizedAttribute)
    }
    /// The app's main standard window.
    static func mainWindow(pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        for name in [kAXMainWindowAttribute, kAXFocusedWindowAttribute] {
            if let w = element(app, name), isUsable(w) { return w }
        }
        return windows(pid: pid).first(where: isUsable)
    }
    /// Any real window, including a hidden app's (some apps report those as "dialogs").
    static func anyWindow(pid: pid_t) -> AXUIElement? {
        if let w = mainWindow(pid: pid) { return w }
        let app = AXUIElementCreateApplication(pid)
        for name in [kAXMainWindowAttribute, kAXFocusedWindowAttribute] {
            if let w = element(app, name), isAnyWindow(w) { return w }
        }
        return windows(pid: pid).first(where: isAnyWindow)
    }
    /// Whether the app has any window at all (minimized ones count).
    static func hasAnyWindow(pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        if element(app, kAXMainWindowAttribute) != nil || element(app, kAXFocusedWindowAttribute) != nil { return true }
        return !windows(pid: pid).isEmpty
    }
    static func frame(_ w: AXUIElement) -> CGRect? {
        guard let p = copy(w, kAXPositionAttribute), let s = copy(w, kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &pt), AXValueGetValue(s as! AXValue, .cgSize, &sz) else { return nil }
        return CGRect(origin: pt, size: sz)
    }
    static func setFrame(_ w: AXUIElement, _ r: CGRect) {
        var pt = r.origin, sz = r.size
        guard let pv = AXValueCreate(.cgPoint, &pt), let sv = AXValueCreate(.cgSize, &sz) else { return }
        AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, sv)
        AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, pv)
        AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, sv)
    }
    static func focus(_ w: AXUIElement, pid: pid_t) {
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(w, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(w, kAXRaiseAction as CFString)
    }
    static func windowID(_ w: AXUIElement) -> CGWindowID? {
        var id: CGWindowID = 0
        return _AXUIElementGetWindow(w, &id) == .success && id != 0 ? id : nil
    }
}

// MARK: - Screen coordinates (AX uses a top-left origin; AppKit uses bottom-left)

enum Screens {
    static var primaryHeight: CGFloat { NSScreen.screens.first?.frame.height ?? 0 }
    static func flip(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }
    /// Usable area (below the menu bar, above the Dock) of the screen holding `r`, in AX coordinates.
    static func visibleAX(for r: CGRect) -> CGRect? {
        let cocoa = flip(r)
        func overlap(_ s: NSScreen) -> CGFloat { let i = s.frame.intersection(cocoa); return i.isNull ? 0 : i.width * i.height }
        guard let screen = NSScreen.screens.max(by: { overlap($0) < overlap($1) }) else { return nil }
        return flip(screen.visibleFrame)
    }
    /// Moves a window frame down if needed so the tab bar fits above it on its screen.
    static func roomForBar(_ r: CGRect) -> CGRect {
        guard let visible = visibleAX(for: r) else { return r }
        var f = r
        let minTop = visible.minY + reservedSpace
        if f.minY < minTop { f.origin.y = minTop }
        if f.maxY > visible.maxY { f.size.height = max(200, visible.maxY - f.minY) }
        return f
    }
    /// Keeps a window's top edge below the tab bar. If its top edge was being dragged
    /// (height changed, bottom stayed put) the bottom is kept; otherwise the window shifts down.
    static func clampBelowBar(_ f: CGRect, previous: CGRect?) -> CGRect {
        guard let v = visibleAX(for: f) else { return f }
        let limit = v.minY + reservedSpace
        guard f.minY < limit - 0.5 else { return f }
        var r = f
        if let p = previous, abs(p.height - f.height) > 0.5, abs(p.maxY - f.maxY) < 1 {
            r.origin.y = limit
            r.size.height = max(100, f.maxY - limit)
        } else {
            r.origin.y = limit
            if r.maxY > v.maxY { r.size.height = max(200, v.maxY - limit) }
        }
        return r
    }
    /// The window's real on-screen frame, straight from the window server. Unlike the
    /// Accessibility position, this updates live while a window is being dragged.
    static func liveBounds(_ wid: CGWindowID) -> CGRect? {
        guard let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], wid) as? [[String: Any]])?.first,
              let dict = info[kCGWindowBounds as String] as? NSDictionary,
              let r = CGRect(dictionaryRepresentation: dict as CFDictionary) else { return nil }
        return r
    }
    /// Window IDs on the current Space, front to back.
    static func windowOrder() -> [CGWindowID] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        return list.compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value }
    }
}

// MARK: - App info

enum Apps {
    static func running(_ bid: String?) -> NSRunningApplication? {
        guard let bid else { return nil }
        return NSRunningApplication.runningApplications(withBundleIdentifier: bid).first { !$0.isTerminated }
    }
    static func url(_ bid: String) -> URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) }
    static func name(_ bid: String) -> String {
        if let n = running(bid)?.localizedName { return n }
        if let u = url(bid) { return FileManager.default.displayName(atPath: u.path).replacingOccurrences(of: ".app", with: "") }
        return bid
    }
    static func icon(_ bid: String) -> NSImage? {
        let img = running(bid)?.icon ?? url(bid).map { NSWorkspace.shared.icon(forFile: $0.path) }
        return img.map(small)
    }
    static func small(_ img: NSImage) -> NSImage {
        let copy = img.copy() as! NSImage
        copy.size = NSSize(width: 16, height: 16)
        return copy
    }
    /// Regular (Dock) apps that are running, sorted by name.
    static func candidates(excluding: Set<String>) -> [NSRunningApplication] {
        let me = Bundle.main.bundleIdentifier
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && !$0.isTerminated }
            .filter { guard let b = $0.bundleIdentifier else { return false }; return b != me && !excluding.contains(b) }
            .sorted { ($0.localizedName ?? "").localizedCaseInsensitiveCompare($1.localizedName ?? "") == .orderedAscending }
    }
}

// MARK: - Unread badges (read from the Dock)

enum DockBadges {
    private(set) static var current: [String: String] = [:]
    /// Re-reads the red badge on every Dock icon. Returns true if anything changed.
    static func poll() -> Bool {
        guard let dock = Apps.running("com.apple.dock") else { return false }
        var found: [String: String] = [:]
        for list in AX.elements(AXUIElementCreateApplication(dock.processIdentifier), kAXChildrenAttribute) {
            for item in AX.elements(list, kAXChildrenAttribute) {
                guard let badge = AX.string(item, "AXStatusLabel"),
                      let url = AX.copy(item, "AXURL") as? URL,
                      let bid = Bundle(url: url)?.bundleIdentifier else { continue }
                found[bid] = badge
            }
        }
        defer { current = found }
        return found != current
    }
}

// MARK: - Menu helpers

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
    override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true }
    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = color.cgColor
        layer?.cornerRadius = radius
        layer?.borderColor = borderColor?.cgColor
        layer?.borderWidth = borderColor == nil ? 0 : 1.5
    }
}

/// Red unread-count pill.
final class BadgeView: NSView {
    var text = "" { didSet { needsDisplay = true } }
    static let font = NSFont.systemFont(ofSize: 9, weight: .bold)
    var size: NSSize {
        if text.isEmpty { return NSSize(width: 8, height: 8) }
        let w = (text as NSString).size(withAttributes: [.font: Self.font]).width
        return NSSize(width: max(14, w + 8), height: 14)
    }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.systemRed.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
        guard !text.isEmpty else { return }
        let attrs: [NSAttributedString.Key: Any] = [.font: Self.font, .foregroundColor: NSColor.white]
        let s = (text as NSString).size(withAttributes: attrs)
        (text as NSString).draw(at: NSPoint(x: bounds.midX - s.width / 2, y: bounds.midY - s.height / 2), withAttributes: attrs)
    }
}

final class FlippedView: NSView { override var isFlipped: Bool { true } }

// MARK: - Tab view

final class TabView: NSView {
    enum Kind { case app, name, add }
    let kind: Kind
    let bid: String?
    var onClick: (() -> Void)?
    var onClose: (() -> Void)?
    var menuProvider: (() -> NSMenu)?
    var onDragBegan: ((TabView, NSPoint) -> Void)?
    var onDragMoved: ((TabView, NSPoint) -> Void)?
    var onDragEnded: ((TabView, NSPoint) -> Void)?

    var active = false { didSet { if active != oldValue { styleLabel() } } }
    var iconOnly = false {
        didSet {
            guard iconOnly != oldValue else { return }
            label.isHidden = iconOnly
            toolTip = baseTooltip ?? (iconOnly ? title : nil)
            needsLayout = true
            needsDisplay = true
        }
    }
    private let title: String
    private let baseTooltip: String?
    private let dimmed: Bool
    private var hovering = false { didSet { if hovering != oldValue { needsDisplay = true } } }
    private var overClose = false { didSet { if overClose != oldValue { needsDisplay = true } } }
    private let label = NSTextField(labelWithString: "")
    private let iconView = NSImageView()
    private let badgeView = BadgeView()
    private var showsClose: Bool { onClose != nil && !iconOnly }
    private var closeRect: NSRect { NSRect(x: bounds.width - 21, y: (bounds.height - 16) / 2, width: 16, height: 16) }
    private static let xmark = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Remove from group")?
        .withSymbolConfiguration(.init(pointSize: 8, weight: .bold))

    /// Width that fits the whole title (used for the group-name label).
    var fittingWidth: CGFloat { label.intrinsicContentSize.width + 20 }

    init(kind: Kind, title: String, bid: String? = nil, icon: NSImage? = nil, dimmed: Bool = false,
         badge: String? = nil, tooltip: String? = nil) {
        self.kind = kind
        self.bid = bid
        self.title = title
        self.baseTooltip = tooltip
        self.dimmed = dimmed
        super.init(frame: .zero)
        toolTip = tooltip
        if let icon {
            iconView.image = icon
            iconView.alphaValue = dimmed ? 0.45 : 1
            addSubview(iconView)
        }
        if let badge {
            badgeView.text = badge
            addSubview(badgeView)
        }
        label.stringValue = title
        label.lineBreakMode = .byTruncatingTail
        label.alignment = kind == .app ? .left : .center
        addSubview(label)
        styleLabel()
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self))
    }
    required init?(coder: NSCoder) { fatalError() }

    private func styleLabel() {
        let size: CGFloat = Prefs.style == .compact ? 11 : 12
        switch kind {
        case .app:
            label.font = .systemFont(ofSize: size, weight: active ? .semibold : .regular)
            label.textColor = dimmed ? .tertiaryLabelColor : (active ? .labelColor : .secondaryLabelColor)
        case .name:
            label.font = .systemFont(ofSize: size, weight: .bold)
            label.textColor = .labelColor
        case .add:
            label.font = .systemFont(ofSize: size + 4, weight: .light)
            label.textColor = .secondaryLabelColor
        }
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        let lh = label.intrinsicContentSize.height
        guard kind == .app else {
            label.frame = NSRect(x: 0, y: (h - lh) / 2, width: bounds.width, height: lh)
            return
        }
        let s: CGFloat = h >= 22 ? 16 : 14
        if iconOnly {
            iconView.frame = NSRect(x: (bounds.width - s) / 2, y: (h - s) / 2, width: s, height: s)
        } else {
            iconView.frame = NSRect(x: 10, y: (h - s) / 2, width: s, height: s)
            let x = 10 + s + 6
            label.frame = NSRect(x: x, y: (h - lh) / 2, width: max(0, bounds.width - x - (showsClose ? 24 : 8)), height: lh)
        }
        // Badge sits on the icon's top-right corner, like on the Dock.
        let b = badgeView.size
        badgeView.frame = NSRect(x: iconView.frame.maxX - (b.width < 10 ? 5 : 8),
                                 y: iconView.frame.maxY - b.height + (b.height < 10 ? 2 : 5),
                                 width: b.width, height: b.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        // The active tab's fill is the bar's sliding highlight; tabs only draw a hover fill.
        if hovering && !active {
            NSColor.labelColor.withAlphaComponent(0.07).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
        }
        if hovering, showsClose, let x = TabView.xmark {
            if overClose {
                NSColor.labelColor.withAlphaComponent(0.15).setFill()
                NSBezierPath(ovalIn: closeRect).fill()
            }
            let color: NSColor = overClose ? .labelColor : .secondaryLabelColor
            let img = x.withSymbolConfiguration(.init(paletteColors: [color])) ?? x
            let s = img.size
            img.draw(in: NSRect(x: closeRect.midX - s.width / 2, y: closeRect.midY - s.height / 2, width: s.width, height: s.height))
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    private func isOverClose(_ windowPoint: NSPoint) -> Bool {
        showsClose && closeRect.insetBy(dx: -3, dy: -3).contains(convert(windowPoint, from: nil))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true; overClose = isOverClose(event.locationInWindow) }
    override func mouseMoved(with event: NSEvent) { hovering = true; overClose = isOverClose(event.locationInWindow) }
    override func mouseExited(with event: NSEvent) { hovering = false; overClose = false }

    /// Click, click the ×, or drag (to reorder / drag off the bar).
    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { rightMouseDown(with: event); return }
        guard let window else { return }
        let start = event.locationInWindow
        let startedOnClose = isOverClose(start)
        var last = start
        var dragging = false
        tracking: while let e = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            last = e.locationInWindow
            guard e.type == .leftMouseDragged else { break tracking }
            if !dragging, onDragBegan != nil, !startedOnClose, hypot(last.x - start.x, last.y - start.y) > 4 {
                dragging = true
                hovering = false
                onDragBegan?(self, start)
            }
            if dragging { onDragMoved?(self, last) }
        }
        if dragging { onDragEnded?(self, last) }
        else if startedOnClose { if isOverClose(last) { onClose?() } }
        else if bounds.contains(convert(last, from: nil)) { onClick?() }
    }
    override func rightMouseDown(with event: NSEvent) {
        if let m = menuProvider?() { NSMenu.popUpContextMenu(m, with: event, for: self) }
    }
}

// MARK: - Tab bar (a glass strip that sits on top of the group's window)

final class TabBar: NSPanel {
    var needsOrder = true
    weak var group: TabGroup?
    var isAnimatingIn: Bool { alphaValue > 0 && alphaValue < 1 }

    private var structure = ""
    private var activeBid: String?
    private let background: NSView
    private let container = NSView()
    private let highlight = FillView()
    private var nameView: TabView?
    private var tabViews: [TabView] = []
    private var plusView: TabView?
    private var tabsStartX: CGFloat = 0
    private var tabW: CGFloat = 0
    private let gap: CGFloat = 2
    private var overlayMode = false
    private var dropOverlay: FillView?

    init() {
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()          // native Liquid Glass
            glass.style = .regular
            glass.cornerRadius = 12
            glass.contentView = container
            background = glass
        } else {
            let fx = NSVisualEffectView()
            fx.material = .titlebar
            fx.blendingMode = .behindWindow
            fx.state = .active
            fx.maskImage = TabBar.roundedMask(radius: 12)
            fx.addSubview(container)
            background = fx
        }
        super.init(contentRect: NSRect(x: 0, y: 0, width: 400, height: barHeight + cornerFill),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = true
        acceptsMouseMovedEvents = true
        // .transient keeps the bar out of Mission Control. Its Space is set explicitly (see Spaces).
        collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        contentView = background
        container.autoresizingMask = [.width, .height]
        highlight.color = NSColor.labelColor.withAlphaComponent(0.14)
        container.addSubview(highlight)
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    static func roundedMask(radius: CGFloat) -> NSImage {
        let side = radius * 2 + 1
        let img = NSImage(size: NSSize(width: side, height: side), flipped: false) { r in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius).fill()
            return true
        }
        img.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        img.resizingMode = .stretch
        return img
    }

    private func setCornerRadius(_ r: CGFloat) {
        if #available(macOS 26.0, *), let glass = background as? NSGlassEffectView {
            glass.cornerRadius = r
        } else if let fx = background as? NSVisualEffectView {
            fx.maskImage = TabBar.roundedMask(radius: r)
        }
    }

    // MARK: Content

    func update(_ g: TabGroup) {
        group = g
        guard draggingTab == nil else { return }      // don't rebuild under a tab being dragged
        let s = Prefs.style.rawValue + "|" + (g.title ?? "") + "|" + g.members.map { bid in
            "\(bid):\(Apps.running(bid) == nil ? 0 : 1)\(g.windowless.contains(bid) ? "w" : ""):\(DockBadges.current[bid] ?? "-")"
        }.joined(separator: ",")
        if s != structure {
            structure = s
            rebuild(g)
        } else if g.activeBid != activeBid {
            setActive(g.activeBid, animated: true)
        }
    }

    private func rebuild(_ g: TabGroup) {
        tabViews.forEach { $0.removeFromSuperview() }
        nameView?.removeFromSuperview()
        plusView?.removeFromSuperview()
        tabViews = []
        nameView = nil

        if let title = g.title {
            let n = TabView(kind: .name, title: title, tooltip: "Click to rename this group")
            n.onClick = { [weak g] in if let g { Huddle.shared.rename(g) } }
            n.menuProvider = { [weak g] in g.map { Huddle.shared.tabMenu($0, $0.active) } ?? NSMenu() }
            container.addSubview(n)
            nameView = n
        }
        for bid in g.members {
            let running = Apps.running(bid) != nil
            let windowless = running && g.windowless.contains(bid)
            let name = Apps.name(bid)
            let tip = !running ? "\(name) isn't open. Click to open it."
                : windowless ? "\(name) has no open window. Click to reopen it." : nil
            let t = TabView(kind: .app, title: name, bid: bid, icon: Apps.icon(bid), dimmed: !running || windowless,
                            badge: DockBadges.current[bid], tooltip: tip)
            t.active = bid == g.activeBid
            t.onClick = { [weak g] in
                guard let g, let i = g.members.firstIndex(of: bid) else { return }
                Huddle.shared.switchTo(g, i, activate: true)
            }
            t.onClose = { [weak g] in if let g { Huddle.shared.remove(bid, from: g) } }
            t.menuProvider = { [weak g] in
                guard let g, let i = g.members.firstIndex(of: bid) else { return NSMenu() }
                return Huddle.shared.tabMenu(g, i)
            }
            t.onDragBegan = { [weak self] in self?.dragBegan($0, $1) }
            t.onDragMoved = { [weak self] in self?.dragMoved($0, $1) }
            t.onDragEnded = { [weak self] in self?.dragEnded($0, $1) }
            container.addSubview(t)
            tabViews.append(t)
        }
        let plus = TabView(kind: .add, title: "+", tooltip: "Add an app to this group")
        plus.onClick = { [weak g, weak plus] in
            guard let g, let plus else { return }
            Huddle.shared.addMenu(g).popUp(positioning: nil, at: NSPoint(x: 0, y: 0), in: plus)
        }
        container.addSubview(plus)
        plusView = plus
        activeBid = g.activeBid
        layoutTabs()
    }

    private func setActive(_ bid: String?, animated: Bool) {
        activeBid = bid
        tabViews.forEach { $0.active = $0.bid == bid }
        placeHighlight(animated: animated)
    }

    /// The active-tab highlight is one view that glides between tabs.
    private func placeHighlight(animated: Bool) {
        guard let t = tabViews.first(where: { $0.bid == activeBid }) else { highlight.isHidden = true; return }
        let wasHidden = highlight.isHidden || highlight.frame.isEmpty
        highlight.isHidden = false
        highlight.radius = t.frame.height / 2
        if animated && !wasHidden && Prefs.animateTabs {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                ctx.allowsImplicitAnimation = true
                highlight.animator().frame = t.frame
            }
        } else {
            highlight.frame = t.frame
        }
    }

    private func slotFrame(_ i: Int) -> NSRect {
        let h = barHeight - 6
        return NSRect(x: tabsStartX + CGFloat(i) * (tabW + gap), y: container.bounds.height - barHeight + 3, width: tabW, height: h)
    }

    private func layoutTabs() {
        container.frame = background.bounds
        let h = barHeight - 6
        let y = container.bounds.height - barHeight + 3
        let pad: CGFloat = 5, plusW = barHeight - 2
        let n = CGFloat(max(1, tabViews.count))
        func width(nameW: CGFloat) -> CGFloat {
            let start = pad + (nameView == nil ? 0 : nameW + 8)
            return min(220, (container.bounds.width - start - plusW - pad - gap * n) / n)
        }
        var nameW = min(180, nameView?.fittingWidth ?? 0)
        var w = width(nameW: nameW)
        // Too tight for names: shrink the group name first, then fall back to icon-only tabs.
        let threshold: CGFloat = Prefs.style == .compact ? 84 : 96
        if w < threshold, nameView != nil { nameW = min(110, nameW); w = width(nameW: nameW) }
        let iconOnly = w < threshold
        w = max(iconOnly ? 30 : 44, w)

        var x = pad
        if let nameView {
            nameView.frame = NSRect(x: x, y: y, width: nameW, height: h)
            x += nameW + 8
        }
        tabsStartX = x
        tabW = w
        for t in tabViews {
            t.iconOnly = iconOnly
            if t !== draggingTab { t.frame = NSRect(x: x, y: y, width: w, height: h) }
            x += w + gap
        }
        plusView?.frame = NSRect(x: x, y: y, width: plusW, height: h)
        if draggingTab == nil { placeHighlight(animated: false) }
        if let o = dropOverlay { o.frame = dropRect() }
    }

    // MARK: Dragging tabs (reorder, or drag off the bar to remove)

    private var draggingTab: TabView?
    private var dragOffsetX: CGFloat = 0
    private var dragFrom = 0
    private var dragTo = 0
    private var dragOff = false

    private func dragBegan(_ t: TabView, _ p: NSPoint) {
        let q = container.convert(p, from: nil)
        draggingTab = t
        dragFrom = tabViews.firstIndex(of: t) ?? 0
        dragTo = dragFrom
        dragOff = false
        dragOffsetX = q.x - t.frame.minX
        t.removeFromSuperview()
        container.addSubview(t)          // draw above the other tabs
    }

    private func dragMoved(_ t: TabView, _ p: NSPoint) {
        let q = container.convert(p, from: nil)
        let stripMid = container.bounds.height - barHeight / 2
        dragOff = abs(q.y - stripMid) > barHeight * 1.4
        let maxX = tabsStartX + CGFloat(tabViews.count - 1) * (tabW + gap)
        t.frame.origin.x = min(max(q.x - dragOffsetX, tabsStartX), maxX)
        t.alphaValue = dragOff ? 0.35 : 1
        let target = dragOff ? dragFrom
            : max(0, min(tabViews.count - 1, Int(((t.frame.minX - tabsStartX) / (tabW + gap)).rounded())))
        if target != dragTo {
            dragTo = target
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.15
                ctx.allowsImplicitAnimation = true
                var slot = 0
                for o in tabViews where o !== t {
                    if slot == dragTo { slot += 1 }
                    o.animator().frame = slotFrame(slot)
                    if o.bid == activeBid { highlight.animator().frame = slotFrame(slot) }
                    slot += 1
                }
            }
        }
        if t.bid == activeBid { highlight.frame = t.frame }
    }

    private func dragEnded(_ t: TabView, _ p: NSPoint) {
        dragMoved(t, p)
        draggingTab = nil
        t.alphaValue = 1
        guard let g = group, let bid = t.bid else { return }
        if dragOff {
            Huddle.shared.remove(bid, from: g)
        } else if dragTo != dragFrom {
            Huddle.shared.moveTab(g, from: dragFrom, to: dragTo)
        } else {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.15
                ctx.allowsImplicitAnimation = true
                t.animator().frame = slotFrame(dragFrom)
                if t.bid == activeBid { highlight.animator().frame = slotFrame(dragFrom) }
            }
        }
    }

    // MARK: Drop target (dragging another app's window onto this bar)

    private func dropRect() -> NSRect {
        NSRect(x: 3, y: container.bounds.height - barHeight + 2, width: container.bounds.width - 6, height: barHeight - 4)
    }

    func setDropTarget(_ appName: String?) {
        if let appName {
            if dropOverlay == nil {
                let o = FillView()
                o.color = NSColor.controlAccentColor.withAlphaComponent(0.22)
                o.borderColor = .controlAccentColor
                let l = NSTextField(labelWithString: "")
                l.font = .systemFont(ofSize: 12, weight: .semibold)
                l.alignment = .center
                l.autoresizingMask = [.width, .minYMargin, .maxYMargin]
                o.addSubview(l)
                container.addSubview(o)
                dropOverlay = o
            }
            guard let o = dropOverlay else { return }
            o.frame = dropRect()
            o.radius = o.frame.height / 2
            if let l = o.subviews.first as? NSTextField {
                l.stringValue = "Add \(appName) to this group"
                let lh = l.intrinsicContentSize.height
                l.frame = NSRect(x: 0, y: (o.bounds.height - lh) / 2, width: o.bounds.width, height: lh)
            }
            level = .floating                 // show above the window being dragged
            alphaValue = 1
            orderFrontRegardless()
        } else if let o = dropOverlay {
            o.removeFromSuperview()
            dropOverlay = nil
            level = .normal
            needsOrder = true
        }
    }

    // MARK: Positioning

    /// Positions the bar for `windowFrame` (AX coordinates). Normally the bar sits above the
    /// window and extends down behind it; in auto-hide mode (or with no room above) it floats
    /// as a pill over the window's top edge. Returns true in that floating "overlay" case.
    @discardableResult
    func position(above windowFrame: CGRect) -> Bool {
        let h = barHeight
        var top = windowFrame.minY - h
        if let visible = Screens.visibleAX(for: windowFrame) { top = max(top, visible.minY) }
        let overlay = Prefs.autoHide || top > windowFrame.minY - h
        let ax = overlay
            ? CGRect(x: windowFrame.minX + 8, y: windowFrame.minY + 4, width: max(120, windowFrame.width - 16), height: h)
            : CGRect(x: windowFrame.minX, y: top, width: windowFrame.width, height: h + cornerFill)
        if overlay != overlayMode {
            overlayMode = overlay
            setCornerRadius(overlay ? h / 2 : 12)
        }
        let r = Screens.flip(ax)
        if frame.size != r.size {
            setFrame(r, display: true)
            layoutTabs()
        } else if frame.origin != r.origin {
            setFrameOrigin(r.origin)
        }
        return overlay
    }
    func hide() {
        if isVisible { orderOut(nil) }
        needsOrder = true
    }
    func invalidate() { structure = "" }
}

// MARK: - Group model

final class TabGroup {
    let id: UUID
    var members: [String]          // bundle identifiers, in tab order
    var active: Int
    var frame: CGRect?             // AX coordinates of the shared window frame
    var title: String?             // your name for the group (nil = list the apps)
    var windows: [String: AXUIElement] = [:]
    var windowless: Set<String> = []   // running members with no open window
    var windowlessSince: Date?
    var placingUntil = Date.distantPast   // still waiting for a launching/reopening app's window
    var syncedFrame: CGRect?       // frame the hidden members were last resized to
    var lastFrameFix = Date.distantPast
    var observer: AXObserver?
    var observedWindow: AXUIElement?
    var activeWID: CGWindowID?
    var dragging = false           // bar is hidden while the window is dragged/resized
    var dragStart: CGRect?         // window frame when the mouse went down
    var revealed = false           // auto-hide: bar currently shown
    var lastHover = Date.distantPast
    var revealUntil = Date.distantPast
    let bar = TabBar()

    init(id: UUID = UUID(), members: [String], active: Int = 0, frame: CGRect? = nil) {
        self.id = id
        self.members = members
        self.active = active
        self.frame = frame
    }
    var activeBid: String? { members.indices.contains(active) ? members[active] : nil }
    var name: String { title ?? members.map(Apps.name).joined(separator: " + ") }

    func stopObserving() {
        if let o = observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(o), .commonModes) }
        observer = nil
        observedWindow = nil
    }
}

struct SavedGroup: Codable {
    var title: String?
    var id: UUID
    var members: [String]
    var active: Int
    var frame: CGRect?
}

// MARK: - New Group / Edit Group window

final class GroupEditor: NSObject, NSWindowDelegate {
    private static var current: GroupEditor?

    private let window: NSWindow
    private weak var group: TabGroup?
    private let isNew: Bool
    private let previousApp: NSRunningApplication?
    private let nameField = NSTextField()
    private let list = NSStackView()
    private let saveButton: NSButton
    private var rows: [(bid: String, check: NSButton)] = []
    private var returnFocus = true

    static func show(editing g: TabGroup?, preselect: String? = nil) {
        current?.window.close()
        let e = GroupEditor(group: g, preselect: preselect)
        current = e
        NSApp.activate()
        e.window.center()
        e.window.makeKeyAndOrderFront(nil)
        e.window.makeFirstResponder(e.nameField)
    }

    private init(group: TabGroup?, preselect: String?) {
        self.group = group
        isNew = group == nil
        previousApp = NSWorkspace.shared.frontmostApplication
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 500),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        saveButton = NSButton(title: group == nil ? "Create Group" : "Save", target: nil, action: nil)
        super.init()
        window.title = isNew ? "New Group" : "Edit Group"
        window.isReleasedWhenClosed = false
        window.delegate = self

        let nameLabel = NSTextField(labelWithString: "Name")
        nameLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        nameField.placeholderString = "e.g. Messaging"
        nameField.stringValue = group?.title ?? ""

        let appsLabel = NSTextField(labelWithString: "Apps")
        appsLabel.font = .systemFont(ofSize: 13, weight: .semibold)

        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 6
        list.translatesAutoresizingMaskIntoConstraints = false
        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(list)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = doc
        scroll.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            list.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: 10),
            list.trailingAnchor.constraint(lessThanOrEqualTo: doc.trailingAnchor, constant: -10),
            list.topAnchor.constraint(equalTo: doc.topAnchor, constant: 8),
            list.bottomAnchor.constraint(equalTo: doc.bottomAnchor, constant: -8),
            doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
        ])

        let hint = NSTextField(wrappingLabelWithString:
            "Apps stay in their group after they quit. When one opens again, Huddle tucks it back into the group.")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor

        let addOther = NSButton(title: "Add Other App…", target: self, action: #selector(addOther))
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancel))
        cancel.keyEquivalent = "\u{1b}"
        saveButton.target = self
        saveButton.action = #selector(save)
        saveButton.keyEquivalent = "\r"
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttons = NSStackView(views: [addOther, spacer, cancel, saveButton])
        buttons.orientation = .horizontal

        let content = NSStackView(views: [nameLabel, nameField, appsLabel, scroll, hint, buttons])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 8
        content.setCustomSpacing(16, after: nameField)
        content.setCustomSpacing(12, after: hint)
        content.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        content.translatesAutoresizingMaskIntoConstraints = false
        let root = NSView()
        root.addSubview(content)
        window.contentView = root
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            content.topAnchor.constraint(equalTo: root.topAnchor),
            content.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            root.widthAnchor.constraint(equalToConstant: 420),
            nameField.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -40),
            scroll.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -40),
            scroll.heightAnchor.constraint(equalToConstant: 260),
            hint.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -40),
            buttons.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -40),
        ])

        // Current members first (checked), then every other open app.
        for bid in group?.members ?? [] { addRow(bid, checked: true) }
        for app in Apps.candidates(excluding: Set(group?.members ?? [])) {
            if let bid = app.bundleIdentifier { addRow(bid, checked: bid == preselect) }
        }
        updateSave()
    }

    private func addRow(_ bid: String, checked: Bool) {
        if let r = rows.first(where: { $0.bid == bid }) { r.check.state = .on; return }
        let check = NSButton(checkboxWithTitle: "", target: self, action: #selector(toggled))
        let title = NSMutableAttributedString()
        if let icon = Apps.icon(bid) {
            let att = NSTextAttachment()
            att.image = icon
            att.bounds = NSRect(x: 0, y: -3, width: 16, height: 16)
            title.append(NSAttributedString(attachment: att))
            title.append(NSAttributedString(string: "  "))
        }
        title.append(NSAttributedString(string: Apps.name(bid), attributes: [.font: NSFont.systemFont(ofSize: 13)]))
        check.attributedTitle = title
        check.state = checked ? .on : .off

        var note = ""
        if let other = Huddle.shared.group(containing: bid), other !== group { note = "in \(other.name)" }
        else if Apps.running(bid) == nil { note = "not open" }
        let noteLabel = NSTextField(labelWithString: note)
        noteLabel.font = .systemFont(ofSize: 11)
        noteLabel.textColor = .secondaryLabelColor

        let row = NSStackView(views: [check, noteLabel])
        row.orientation = .horizontal
        row.spacing = 8
        list.addArrangedSubview(row)
        rows.append((bid, check))
    }

    private var checked: [String] { rows.filter { $0.check.state == .on }.map(\.bid) }

    private func updateSave() {
        saveButton.isEnabled = checked.count >= 2
        saveButton.toolTip = checked.count >= 2 ? nil : "Pick at least two apps"
    }

    @objc private func toggled() { updateSave() }

    @objc private func addOther() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        panel.beginSheetModal(for: window) { [weak self] result in
            guard let self, result == .OK else { return }
            for url in panel.urls {
                if let bid = Bundle(url: url)?.bundleIdentifier, bid != Bundle.main.bundleIdentifier { self.addRow(bid, checked: true) }
            }
            self.updateSave()
        }
    }

    @objc private func save() {
        let t = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let members = checked
        guard members.count >= 2 else { return }
        if !isNew && group == nil { window.close(); return }   // group was removed meanwhile
        returnFocus = false
        window.close()
        Huddle.shared.applyEditor(group: group, members: members, title: t.isEmpty ? nil : t,
                                  anchor: previousApp?.bundleIdentifier)
    }

    @objc private func cancel() { window.close() }

    func windowWillClose(_ notification: Notification) {
        if returnFocus, let app = previousApp, app.bundleIdentifier != Bundle.main.bundleIdentifier { app.activate() }
        DispatchQueue.main.async { if GroupEditor.current === self { GroupEditor.current = nil } }
    }
}

// MARK: - Controller

final class Huddle: NSObject, NSMenuDelegate {
    static let shared = Huddle()

    private(set) var groups: [TabGroup] = []
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let me = Bundle.main.bundleIdentifier ?? ""
    private var suppressUntil = Date.distantPast
    private var switchTarget: String?
    private var trusted = false
    private var tick = 0
    private var displayLink: CADisplayLink?
    private var mouseMonitor: Any?
    private var lastSaved: Data?
    private var hotKeys: [EventHotKeyRef?] = []

    func start() {
        statusItem.button?.image = NSImage(systemSymbolName: "rectangle.stack", accessibilityDescription: "Huddle")
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(self, selector: #selector(appActivated(_:)), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        nc.addObserver(self, selector: #selector(appLaunched(_:)), name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        nc.addObserver(self, selector: #selector(appTerminated(_:)), name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        nc.addObserver(self, selector: #selector(spaceChanged), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        nc.addObserver(self, selector: #selector(refreshAll), name: NSWorkspace.didHideApplicationNotification, object: nil)
        nc.addObserver(self, selector: #selector(refreshAll), name: NSWorkspace.didUnhideApplicationNotification, object: nil)

        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        trusted = AXIsProcessTrustedWithOptions(opts)

        load()
        registerHotKeys()
        _ = DockBadges.poll()

        // Per-frame work (following drags) only runs while a mouse button is down; it's
        // paused the rest of the time to save battery.
        if let link = NSScreen.main?.displayLink(target: self, selector: #selector(displayTick)) {
            link.isPaused = true
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged]) { _ in
            Huddle.shared.displayLink?.isPaused = false
        }
        // Everything else: 20×/s, with most work done far less often (see heavyTick).
        let timer = Timer(timeInterval: 1.0 / 20, repeats: true) { _ in Huddle.shared.heavyTick() }
        RunLoop.main.add(timer, forMode: .common)

        if trusted { restoreGroups() }
    }

    func stop() {
        save()
        for g in groups { for bid in g.members { if let a = Apps.running(bid), a.isHidden { a.unhide() } } }
    }

    private func restoreGroups() {
        for g in groups where Apps.running(g.activeBid) != nil { switchTo(g, g.active, activate: false) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.syncHiddenFrames() }
    }

    // MARK: Main loop

    @objc private func displayTick() { trackDrags(mouseDown: NSEvent.pressedMouseButtons != 0) }

    private func heavyTick() {
        tick += 1
        if displayLink == nil { trackDrags(mouseDown: NSEvent.pressedMouseButtons != 0) }
        if tick % 20 == 0 {
            let was = trusted
            trusted = AXIsProcessTrusted()
            if trusted && !was { restoreGroups() }
        }
        updateHotKeys()
        guard trusted, !groups.isEmpty else { return }
        var all = false
        if tick % 30 == 0, DockBadges.poll() { all = true }       // unread badges, every 1.5 s
        if tick % 40 == 0 { updateWindowless() }                   // closed windows, every 2 s
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        // The group you're using refreshes 10×/s; the others 2×/s.
        let busy = groups.filter { all || tick % 10 == 0 || (tick % 2 == 0 && ($0.activeBid == front || front == me)) }
        if !busy.isEmpty {
            let order = Screens.windowOrder()
            for g in busy { refresh(g, order: order) }
        }
        if Prefs.autoHide { updateAutoHide() }
        if tick % 20 == 0 { syncHiddenFrames() }
        if tick % 80 == 0 { save() }
    }

    @objc func refreshAll() {
        guard trusted else { return }
        let order = Screens.windowOrder()
        for g in groups { refresh(g, order: order) }
    }

    @objc private func spaceChanged() {
        refreshAll()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { self.refreshAll() }
    }

    private func window(_ g: TabGroup, _ bid: String, pid: pid_t) -> AXUIElement? {
        if let w = g.windows[bid], AX.isUsable(w), AX.frame(w) != nil { return w }
        let w = AX.mainWindow(pid: pid)
        g.windows[bid] = w
        return w
    }

    // MARK: Live window tracking

    /// Subscribes to move/resize notifications for the group's active window.
    private func observe(_ g: TabGroup, _ w: AXUIElement, pid: pid_t) {
        if let o = g.observedWindow, CFEqual(o, w) { return }
        g.stopObserving()
        var obs: AXObserver?
        let created = AXObserverCreate(pid, { _, _, _, refcon in
            guard let refcon else { return }
            Huddle.shared.windowChanged(Unmanaged<TabGroup>.fromOpaque(refcon).takeUnretainedValue())
        }, &obs)
        guard created == .success, let obs else { return }
        let ref = Unmanaged.passUnretained(g).toOpaque()
        AXObserverAddNotification(obs, w, kAXMovedNotification as CFString, ref)
        AXObserverAddNotification(obs, w, kAXResizedNotification as CFString, ref)
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
        g.observer = obs
        g.observedWindow = w
    }

    /// Called the instant the active window moves or resizes.
    func windowChanged(_ g: TabGroup) {
        guard groups.contains(where: { $0 === g }), Date() > suppressUntil,
              let w = g.observedWindow, var f = AX.frame(w) else { return }
        // Don't let the window's top edge go into the tab bar's space.
        let clamped = Screens.clampBelowBar(f, previous: g.frame)
        if clamped != f {
            AX.setFrame(w, clamped)
            f = AX.frame(w) ?? clamped
        }
        g.frame = f
        if g.bar.isVisible {
            let live = clamped == f ? g.activeWID.flatMap(Screens.liveBounds) : nil
            g.bar.position(above: live ?? f)
        }
    }

    // MARK: Drags

    private var mouseWasDown = false
    private var dragProbed: String?
    private var dragApp: (bid: String, wid: CGWindowID, start: CGRect)?
    private var movingWindow = false
    private var dropGroup: TabGroup?

    private func trackDrags(mouseDown: Bool) {
        defer {
            mouseWasDown = mouseDown
            if !mouseDown { displayLink?.isPaused = true }
        }
        let frontApp = NSWorkspace.shared.frontmostApplication
        let front = frontApp?.bundleIdentifier
        if mouseDown {
            // 1. A separate window can't stay perfectly glued to another app's window mid-drag,
            //    so a group's bar disappears while its window is moved/resized.
            for g in groups where g.activeBid == front {
                guard let wid = g.activeWID, let live = Screens.liveBounds(wid) else { continue }
                if g.dragStart == nil { g.dragStart = live; continue }
                if !g.dragging, let start = g.dragStart, live != start {
                    g.dragging = true
                    g.bar.alphaValue = 0
                    g.bar.ignoresMouseEvents = true
                }
            }
            // 2. Dragging any window over another group's tab bar offers to add it there.
            guard let frontApp, let fb = front, fb != me else { return }
            if !mouseWasDown || dragProbed != fb {
                dragProbed = fb
                if let w = AX.mainWindow(pid: frontApp.processIdentifier), let wid = AX.windowID(w),
                   let live = Screens.liveBounds(wid) {
                    dragApp = (fb, wid, live)
                } else {
                    dragApp = nil
                }
                movingWindow = false
            } else if let d = dragApp, !movingWindow, let live = Screens.liveBounds(d.wid),
                      live.origin != d.start.origin, live.size == d.start.size {
                movingWindow = true          // the window itself is moving (not being resized)
            }
            if movingWindow, let d = dragApp { updateDropTarget(for: d.bid) }
        } else if mouseWasDown {
            if let g = dropGroup, let d = dragApp {
                g.bar.setDropTarget(nil)
                dropGroup = nil
                add(d.bid, to: g)
            }
            dragApp = nil
            dragProbed = nil
            movingWindow = false
            for g in groups {
                g.dragStart = nil
                guard g.dragging else { continue }
                g.dragging = false
                if let wid = g.activeWID, let live = Screens.liveBounds(wid) { g.bar.position(above: live) }
                windowChanged(g)        // apply the "stay below the tabs" rule to the final frame
                refreshAll()
                fade(g, to: Prefs.autoHide ? (g.revealed ? 1 : 0) : 1)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.syncHiddenFrames() }
        }
    }

    private func updateDropTarget(for bid: String) {
        let mouse = NSEvent.mouseLocation
        var hit: TabGroup?
        for g in groups where !g.members.contains(bid) && g.bar.isVisible && g.bar.isOnActiveSpace {
            if Prefs.autoHide { g.revealUntil = Date().addingTimeInterval(0.4) }   // show hidden bars as targets
            let f = g.bar.frame
            let strip = NSRect(x: f.minX, y: f.maxY - barHeight - 10, width: f.width, height: barHeight + 20)
            if strip.contains(mouse) { hit = g; break }
        }
        guard hit !== dropGroup else { return }
        dropGroup?.bar.setDropTarget(nil)
        hit?.bar.setDropTarget(Apps.name(bid))
        dropGroup = hit
    }

    private func fade(_ g: TabGroup, to alpha: CGFloat) {
        g.bar.ignoresMouseEvents = alpha == 0
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.15
            g.bar.animator().alphaValue = alpha
        }
    }

    // MARK: Auto-hide

    /// Shows a group's bar while the pointer touches the window's top edge (or is over the bar).
    private func updateAutoHide() {
        let mouse = NSEvent.mouseLocation
        let now = Date()
        for g in groups where g.bar.isVisible {
            guard let wid = g.activeWID, let wf = Screens.liveBounds(wid) else { continue }
            let win = Screens.flip(wf)
            let edge = NSRect(x: win.minX, y: win.maxY - 8, width: win.width, height: 12)
            let overBar = g.revealed && g.bar.frame.insetBy(dx: -8, dy: -8).contains(mouse)
            if edge.contains(mouse) || overBar || now < g.revealUntil { g.lastHover = now }
            let want = !g.dragging && now.timeIntervalSince(g.lastHover) < 0.6
            if want != g.revealed {
                g.revealed = want
                fade(g, to: want ? 1 : 0)
            }
        }
    }

    // MARK: Refresh

    private func refresh(_ g: TabGroup, order: [CGWindowID]) {
        let settled = Date() > suppressUntil
        // Self-heal: if the "active" tab is hidden/closed but another app in the group is showing,
        // treat the showing one as active so its bar appears.
        if settled, Apps.running(g.activeBid)?.isHidden ?? true,
           let visible = g.members.firstIndex(where: { $0 != g.activeBid && Apps.running($0)?.isHidden == false }) {
            g.active = visible
        }
        g.bar.update(g)
        guard let bid = g.activeBid, let app = Apps.running(bid), !app.isHidden else { g.bar.hide(); return }
        guard let w = window(g, bid, pid: app.processIdentifier), var f = AX.frame(w),
              let wid = AX.windowID(w), !AX.bool(w, "AXFullScreen"), let space = Spaces.of(Int(wid))
        else {
            g.bar.hide()
            handleMissingWindow(g, app)
            return
        }
        g.windowlessSince = nil
        if g.windowless.remove(bid) != nil { g.bar.update(g) }
        observe(g, w, pid: app.processIdentifier)
        g.activeWID = wid
        if settled {
            // Fallback for apps that don't send move/resize notifications: fix it up after the
            // mouse is released (at most once a second).
            let fixed = Screens.clampBelowBar(f, previous: g.frame)
            if fixed != f, NSEvent.pressedMouseButtons == 0, Date().timeIntervalSince(g.lastFrameFix) > 1 {
                g.lastFrameFix = Date()
                AX.setFrame(w, fixed)
                f = AX.frame(w) ?? f
            }
            if f != g.frame { g.frame = f }
        }
        let bar = g.bar
        // Position from the live on-screen frame (the Accessibility frame lags during drags).
        let overlay = bar.position(above: Screens.liveBounds(wid) ?? f)
        var justShown = false
        if !bar.isVisible {
            bar.alphaValue = 0          // order in invisibly, then move to the right Space
            bar.orderFrontRegardless()
            bar.needsOrder = true
            justShown = true
        }
        if Spaces.of(bar.windowNumber) != space {
            Spaces.move(bar.windowNumber, to: space)
            bar.needsOrder = true
        }
        // Normally the bar is stacked directly *below* the app window, so the window covers the
        // corner-fill strip except at its rounded corners. In overlay mode it goes just above it.
        if space == Spaces.active && bar.level == .normal {
            let barID = CGWindowID(bar.windowNumber)
            let wi = order.firstIndex(of: wid), bi = order.firstIndex(of: barID)
            let inPlace = wi != nil && bi != nil && bi! == wi! + (overlay ? -1 : 1)
            if bar.needsOrder || !inPlace {
                bar.order(overlay ? .above : .below, relativeTo: Int(wid))
                bar.needsOrder = false
            }
        }
        if Prefs.autoHide {
            if justShown { bar.alphaValue = g.revealed ? 1 : 0 }
            bar.ignoresMouseEvents = !g.revealed
        } else if !g.dragging && bar.alphaValue < 1 && !bar.isAnimatingIn {
            bar.alphaValue = 1
            bar.ignoresMouseEvents = false
        }
    }

    /// The active tab's app is running but has no window to show.
    private func handleMissingWindow(_ g: TabGroup, _ app: NSRunningApplication) {
        guard Date() > suppressUntil, Date() > g.placingUntil, NSEvent.pressedMouseButtons == 0,
              let bid = app.bundleIdentifier else { return }
        // Apps that just launched take a moment to open their first window.
        if let launched = app.launchDate, Date().timeIntervalSince(launched) < 10 { return }
        if AX.hasAnyWindow(pid: app.processIdentifier) { g.windowlessSince = nil; return }  // minimized, full screen…
        guard let since = g.windowlessSince else { g.windowlessSince = Date(); return }
        guard Date().timeIntervalSince(since) > 0.6 else { return }
        g.windowlessSince = nil
        g.windowless.insert(bid)
        // Like closing a browser tab: show the nearest app in the group that still has a window.
        let i = g.active
        let next = g.members.indices
            .filter { $0 != i && Apps.running(g.members[$0]) != nil && !g.windowless.contains(g.members[$0]) }
            .min { abs($0 - i) < abs($1 - i) }
        if let next { switchTo(g, next, activate: app.isActive) } else { g.bar.update(g) }
    }

    /// Marks which running members have no window at all (shown as dimmed "reopen" tabs).
    private func updateWindowless() {
        for g in groups {
            var s = Set<String>()
            for bid in g.members {
                if let a = Apps.running(bid), !AX.hasAnyWindow(pid: a.processIdentifier) { s.insert(bid) }
            }
            if s != g.windowless { g.windowless = s; g.bar.update(g) }
        }
    }

    /// Keeps hidden members' windows at the group's size, so switching tabs is just show/hide.
    private func syncHiddenFrames() {
        guard trusted, NSEvent.pressedMouseButtons == 0, Date() > suppressUntil else { return }
        for g in groups {
            guard let f = g.frame, f != g.syncedFrame else { continue }
            for bid in g.members where bid != g.activeBid {
                guard let a = Apps.running(bid), a.isHidden else { continue }
                // Prefer the window this tab last showed; otherwise the app's biggest-looking window
                // (never resize a small panel or dialog to the group's size).
                var w = g.windows[bid].flatMap { AX.frame($0) != nil ? $0 : nil }
                if w == nil, let any = AX.anyWindow(pid: a.processIdentifier), let af = AX.frame(any),
                   af.width >= 400, af.height >= 300 { w = any }
                guard let w else { continue }
                if AX.frame(w) != f { AX.setFrame(w, f) }
            }
            g.syncedFrame = f
        }
    }

    // MARK: Switching tabs

    func switchTo(_ g: TabGroup, _ index: Int, activate: Bool) {
        guard g.members.indices.contains(index) else { return }
        let previous = g.active
        g.active = index
        g.revealUntil = Date().addingTimeInterval(1.2)    // auto-hide: flash the bar so you see the switch
        let bid = g.members[index]
        suppressUntil = Date().addingTimeInterval(0.5)
        switchTarget = bid
        g.bar.update(g)
        guard let app = Apps.running(bid) else {
            // Not open yet: launch it. When it activates, appActivated() places it.
            g.placingUntil = Date().addingTimeInterval(10)
            if let url = Apps.url(bid) {
                let cfg = NSWorkspace.OpenConfiguration()
                cfg.activates = true
                NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, _ in }
            }
            refreshAll()
            return
        }
        if app.isHidden { app.unhide() }
        place(g, app, previous: previous, attempts: 15, activate: activate)
        save()
    }

    private func place(_ g: TabGroup, _ app: NSRunningApplication, previous: Int, attempts: Int, activate: Bool) {
        guard let bid = app.bundleIdentifier, g.activeBid == bid else { return }
        let pid = app.processIdentifier
        if let w = AX.mainWindow(pid: pid) {
            g.windows[bid] = w
            g.windowless.remove(bid)
            if g.frame == nil, let f = AX.frame(w) { g.frame = Screens.roomForBar(f) }
            if let f = g.frame, AX.frame(w) != f { AX.setFrame(w, f) }   // usually already in place
            if activate { app.activate(); AX.focus(w, pid: pid) }
            hideOthers(g, except: bid, focus: activate ? app : nil)
        } else if attempts > 0 {
            g.placingUntil = Date().addingTimeInterval(0.6)
            if attempts == 15 {
                // Running but no window (e.g. you closed it): "reopen" it like clicking its Dock icon.
                if let url = app.bundleURL {
                    let cfg = NSWorkspace.OpenConfiguration()
                    cfg.activates = activate
                    NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, _ in }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                self.place(g, app, previous: previous, attempts: attempts - 1, activate: activate)
            }
        } else if previous != g.active, g.members.indices.contains(previous) {
            g.active = previous   // the app never showed a window; stay on the old tab
            refreshAll()
        }
    }

    private func hideOthers(_ g: TabGroup, except bid: String, focus app: NSRunningApplication?) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
            for other in g.members where other != bid {
                if let a = Apps.running(other), !a.isHidden { a.hide() }
            }
            if let app, !app.isActive {
                app.activate()
                AXUIElementSetAttributeValue(AXUIElementCreateApplication(app.processIdentifier),
                                             kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            }
            self.refreshAll()
        }
    }

    func cycle(_ step: Int) {
        guard let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
              let g = group(containing: front), g.members.count > 1 else { return }
        let n = g.members.count
        switchTo(g, ((g.active + step) % n + n) % n, activate: true)
    }

    // MARK: App events

    @objc private func appActivated(_ n: Notification) {
        guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bid = app.bundleIdentifier, bid != me else { return }
        if let g = group(containing: bid), let i = g.members.firstIndex(of: bid) {
            let switching = Date() < suppressUntil
            if switching, let t = switchTarget, t != bid, g.members.contains(t) {
                // Side effect of hiding the old tab; ignore.
            } else if i != g.active {
                // ⌘Tab / Dock click on another app in the group → switch to its tab.
                switchTo(g, i, activate: false)
            } else if !switching {
                // Active tab came forward (e.g. just launched or reopened): make sure it's in place.
                let othersVisible = g.members.contains { $0 != bid && Apps.running($0)?.isHidden == false }
                let w = AX.mainWindow(pid: app.processIdentifier)
                if othersVisible || w == nil || (g.frame != nil && w.flatMap(AX.frame) != g.frame) {
                    place(g, app, previous: i, attempts: 15, activate: false)
                }
            }
        }
        updateHotKeys()
        refreshAll()
    }

    /// A grouped app opened in the background (e.g. at login): tuck its window into the group.
    @objc private func appLaunched(_ n: Notification) {
        guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bid = app.bundleIdentifier, let g = group(containing: bid), g.activeBid != bid else { return }
        g.bar.invalidate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.tuckIn(g, app, attempts: 20) }
    }

    private func tuckIn(_ g: TabGroup, _ app: NSRunningApplication, attempts: Int) {
        guard let bid = app.bundleIdentifier, !app.isTerminated, groups.contains(where: { $0 === g }),
              g.activeBid != bid, !app.isActive else { return }   // if it came forward, it's the active tab now
        if let w = AX.mainWindow(pid: app.processIdentifier) {
            if let f = g.frame { AX.setFrame(w, f) }
            if Apps.running(g.activeBid) != nil { app.hide() }
            refreshAll()
        } else if attempts > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { self.tuckIn(g, app, attempts: attempts - 1) }
        }
    }

    @objc private func appTerminated(_ n: Notification) {
        guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bid = app.bundleIdentifier else { return }
        for g in groups where g.members.contains(bid) {
            g.windows[bid] = nil
            g.windowless.remove(bid)
            g.bar.invalidate()
            if g.activeBid == bid,
               let next = g.members.indices.first(where: { g.members[$0] != bid && Apps.running(g.members[$0]) != nil }) {
                switchTo(g, next, activate: false)
            }
        }
        refreshAll()
    }

    // MARK: Group editing

    func group(containing bid: String) -> TabGroup? { groups.first { $0.members.contains(bid) } }

    /// Applies the New Group / Edit Group window.
    func applyEditor(group g: TabGroup?, members bids: [String], title: String?, anchor: String?) {
        guard bids.count >= 2 else { return }
        if let g {
            let oldActive = g.activeBid
            let removed = g.members.filter { !bids.contains($0) }
            for bid in bids where !g.members.contains(bid) { detach(bid) }   // pull from other groups
            g.members = bids
            g.title = title
            for bid in removed {
                g.windows[bid] = nil
                if let a = Apps.running(bid), a.isHidden { a.unhide() }
            }
            let i = oldActive.flatMap { bids.firstIndex(of: $0) } ?? bids.firstIndex { Apps.running($0) != nil } ?? 0
            g.bar.invalidate()
            g.syncedFrame = nil
            switchTo(g, i, activate: true)
        } else {
            for bid in bids { detach(bid) }
            let anchorBid = anchor.flatMap { bids.contains($0) ? $0 : nil }
                ?? bids.first { Apps.running($0) != nil } ?? bids[0]
            let g = TabGroup(members: bids, active: bids.firstIndex(of: anchorBid) ?? 0)
            g.title = title
            if let a = Apps.running(anchorBid), let w = AX.mainWindow(pid: a.processIdentifier), let f = AX.frame(w) {
                g.frame = Screens.roomForBar(f)
                AX.setFrame(w, g.frame!)
            }
            groups.append(g)
            switchTo(g, g.active, activate: true)
        }
        save()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self.syncHiddenFrames() }
    }

    func add(_ bid: String, to g: TabGroup) {
        guard !g.members.contains(bid) else { return }
        detach(bid)
        g.members.append(bid)
        g.syncedFrame = nil
        switchTo(g, g.members.count - 1, activate: true)
        save()
    }

    func moveTab(_ g: TabGroup, from: Int, to: Int) {
        guard g.members.indices.contains(from), g.members.indices.contains(to), from != to else { return }
        let activeBid = g.activeBid
        let bid = g.members.remove(at: from)
        g.members.insert(bid, at: to)
        if let activeBid, let i = g.members.firstIndex(of: activeBid) { g.active = i }
        refreshAll()
        save()
    }

    private func detach(_ bid: String) {
        if let g = group(containing: bid) { remove(bid, from: g) }
    }

    func remove(_ bid: String, from g: TabGroup) {
        guard let i = g.members.firstIndex(of: bid) else { return }
        let wasActive = i == g.active
        g.members.remove(at: i)
        g.windows[bid] = nil
        g.windowless.remove(bid)
        if let a = Apps.running(bid), a.isHidden { a.unhide() }
        if g.members.count < 2 { dissolve(g); return }
        if i < g.active { g.active -= 1 }
        g.active = min(g.active, g.members.count - 1)
        if wasActive { switchTo(g, g.active, activate: true) }
        refreshAll()
        save()
    }

    func dissolve(_ g: TabGroup) {
        for bid in g.members { if let a = Apps.running(bid), a.isHidden { a.unhide() } }
        g.bar.hide()
        g.stopObserving()
        groups.removeAll { $0 === g }
        save()
    }

    /// Asks for a group name. An empty name goes back to listing the apps.
    func rename(_ g: TabGroup) {
        let alert = NSAlert()
        alert.messageText = "Rename group"
        alert.informativeText = g.members.map(Apps.name).joined(separator: ", ")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = g.title ?? ""
        field.placeholderString = "e.g. Messaging"
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        NSApp.activate()
        if alert.runModal() == .alertFirstButtonReturn {
            let t = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            g.title = t.isEmpty ? nil : t
            g.bar.invalidate()
            save()
        }
        // Hand focus back to the group's app.
        if let app = Apps.running(g.activeBid) {
            app.activate()
            AXUIElementSetAttributeValue(AXUIElementCreateApplication(app.processIdentifier),
                                         kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        }
        refreshAll()
    }

    // MARK: Tab bar settings

    private func applyBarSettings() {
        for g in groups {
            g.bar.invalidate()
            g.syncedFrame = nil
            g.revealed = false
            g.lastFrameFix = .distantPast
            if let w = g.observedWindow, let f = AX.frame(w) {
                let fixed = Screens.clampBelowBar(f, previous: nil)
                if fixed != f { AX.setFrame(w, fixed); g.frame = AX.frame(w) ?? fixed }
            }
            g.bar.needsOrder = true
            g.bar.alphaValue = Prefs.autoHide ? 0 : 1
            g.bar.ignoresMouseEvents = Prefs.autoHide
        }
        refreshAll()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.syncHiddenFrames() }
    }

    // MARK: Menus

    func addMenu(_ g: TabGroup) -> NSMenu {
        let m = NSMenu()
        let apps = Apps.candidates(excluding: Set(g.members))
        if apps.isEmpty { m.addItem(disabledItem("No other apps are open")) }
        for a in apps {
            guard let b = a.bundleIdentifier else { continue }
            var title = a.localizedName ?? b
            if let other = group(containing: b) { title += "  (moves from \(other.name))" }
            m.addItem(ActionItem(title, image: a.icon.map(Apps.small)) { [weak g] in
                if let g { Huddle.shared.add(b, to: g) }
            })
        }
        m.addItem(.separator())
        m.addItem(ActionItem("Edit Group…") { [weak g] in if let g { GroupEditor.show(editing: g) } })
        return m
    }

    func tabMenu(_ g: TabGroup, _ i: Int) -> NSMenu {
        let m = NSMenu()
        guard g.members.indices.contains(i) else { return m }
        let bid = g.members[i]
        m.addItem(ActionItem(g.title == nil ? "Name This Group…" : "Rename “\(g.name)”…") { [weak g] in
            if let g { Huddle.shared.rename(g) }
        })
        m.addItem(ActionItem("Edit Group…") { [weak g] in if let g { GroupEditor.show(editing: g) } })
        m.addItem(.separator())
        m.addItem(ActionItem("Remove \(Apps.name(bid)) from Group") { [weak g] in if let g { Huddle.shared.remove(bid, from: g) } })
        m.addItem(ActionItem("Ungroup All") { [weak g] in if let g { Huddle.shared.dissolve(g) } })
        m.addItem(.separator())
        m.addItem(submenuItem("Add App", addMenu(g)))
        return m
    }

    private func groupMenu(_ g: TabGroup) -> NSMenu {
        let m = NSMenu()
        for (i, bid) in g.members.enumerated() {
            var title = Apps.name(bid)
            if let badge = DockBadges.current[bid] { title += badge.isEmpty ? "  •" : "  (\(badge))" }
            m.addItem(ActionItem(title, image: Apps.icon(bid), state: i == g.active ? .on : .off) { [weak g] in
                if let g { Huddle.shared.switchTo(g, i, activate: true) }
            })
        }
        m.addItem(.separator())
        m.addItem(ActionItem("Edit Group…") { [weak g] in if let g { GroupEditor.show(editing: g) } })
        m.addItem(ActionItem(g.title == nil ? "Name Group…" : "Rename…") { [weak g] in if let g { Huddle.shared.rename(g) } })
        m.addItem(submenuItem("Add App", addMenu(g)))
        m.addItem(ActionItem("Ungroup") { [weak g] in if let g { Huddle.shared.dissolve(g) } })
        return m
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        trusted = AXIsProcessTrusted()
        if !trusted {
            menu.addItem(ActionItem("⚠︎ Grant Accessibility Access…") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
            })
            menu.addItem(.separator())
        }

        // The app you were using before clicking the menu bar icon.
        let front = NSWorkspace.shared.frontmostApplication
        let fb = front?.activationPolicy == .regular ? front?.bundleIdentifier : nil
        let frontBid = fb == me ? nil : fb
        menu.addItem(ActionItem("New Group…") { GroupEditor.show(editing: nil, preselect: frontBid) })
        if let frontBid {
            if let fg = group(containing: frontBid) {
                menu.addItem(submenuItem("Add App to \(fg.name)", addMenu(fg)))
            } else if !groups.isEmpty {
                let sub = NSMenu()
                for g in groups {
                    sub.addItem(ActionItem(g.name, image: Apps.icon(g.activeBid ?? "")) { [weak g] in
                        if let g { Huddle.shared.add(frontBid, to: g) }
                    })
                }
                menu.addItem(submenuItem("Add \(Apps.name(frontBid)) to", sub))
            }
        }

        if !groups.isEmpty {
            menu.addItem(.separator())
            menu.addItem(disabledItem("Groups"))
            for g in groups {
                let item = submenuItem(g.name, groupMenu(g))
                item.image = Apps.icon(g.activeBid ?? "")
                if g.title != nil { item.toolTip = g.members.map(Apps.name).joined(separator: ", ") }
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())
        let barMenu = NSMenu()
        barMenu.addItem(ActionItem("Standard", state: Prefs.style == .standard ? .on : .off) {
            Prefs.style = .standard; Huddle.shared.applyBarSettings()
        })
        barMenu.addItem(ActionItem("Compact", state: Prefs.style == .compact ? .on : .off) {
            Prefs.style = .compact; Huddle.shared.applyBarSettings()
        })
        barMenu.addItem(.separator())
        barMenu.addItem(ActionItem("Auto-Hide", state: Prefs.autoHide ? .on : .off) {
            Prefs.autoHide.toggle(); Huddle.shared.applyBarSettings()
        })
        barMenu.addItem(disabledItem("Shows tabs when the pointer touches a window's top edge"))
        barMenu.addItem(.separator())
        barMenu.addItem(ActionItem("Animate Tab Switching", state: Prefs.animateTabs ? .on : .off) {
            Prefs.animateTabs.toggle()
        })
        menu.addItem(submenuItem("Tab Bar", barMenu))
        menu.addItem(disabledItem("⌘J / ⌘K: previous / next tab"))
        let enabled = SMAppService.mainApp.status == .enabled
        menu.addItem(ActionItem("Open at Login", state: enabled ? .on : .off) {
            do {
                if enabled { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() }
            } catch { NSLog("Huddle: login item change failed: \(error)") }
        })
        menu.addItem(ActionItem("Quit Huddle") { NSApp.terminate(nil) })
    }

    // MARK: Hotkeys (⌘J previous tab, ⌘K next tab)
    // Only registered while a grouped app is frontmost, so ⌘J/⌘K keep working normally everywhere else.

    private func registerHotKeys() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            let step = hk.id == 1 ? -1 : 1   // ⌘J = previous (left), ⌘K = next (right)
            DispatchQueue.main.async { Huddle.shared.cycle(step) }
            return noErr
        }, 1, &spec, nil, nil)
    }

    private func updateHotKeys() {
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let want = trusted && front.map { group(containing: $0) != nil } == true
        guard want != !hotKeys.isEmpty else { return }
        if want {
            for (id, key) in [(UInt32(1), kVK_ANSI_J), (UInt32(2), kVK_ANSI_K)] {
                var ref: EventHotKeyRef?
                RegisterEventHotKey(UInt32(key), UInt32(cmdKey), EventHotKeyID(signature: OSType(0x4855444C), id: id),
                                    GetApplicationEventTarget(), 0, &ref)
                hotKeys.append(ref)
            }
        } else {
            hotKeys.forEach { if let r = $0 { UnregisterEventHotKey(r) } }
            hotKeys.removeAll()
        }
    }

    // MARK: Persistence

    func save() {
        let saved = groups.map { SavedGroup(title: $0.title, id: $0.id, members: $0.members, active: $0.active, frame: $0.frame) }
        guard let data = try? JSONEncoder().encode(saved), data != lastSaved else { return }
        UserDefaults.standard.set(data, forKey: "groups")
        lastSaved = data
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: "groups"),
              let saved = try? JSONDecoder().decode([SavedGroup].self, from: data) else { return }
        lastSaved = data
        groups = saved.filter { $0.members.count >= 2 }.map {
            let g = TabGroup(id: $0.id, members: $0.members, active: min(max(0, $0.active), $0.members.count - 1), frame: $0.frame)
            g.title = $0.title
            return g
        }
    }
}

// MARK: - App entry

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) { Huddle.shared.start() }
    func applicationWillTerminate(_ notification: Notification) { Huddle.shared.stop() }
}

@main
enum Main {
    static let delegate = AppDelegate()
    static func main() {
        let app = NSApplication.shared
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
