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
    /// Moves one of *our own* windows (the window server refuses this for other apps' windows).
    static func move(_ wid: Int, to space: UInt64) { CGSMoveWindowsToManagedSpace(cid, [wid] as CFArray, space) }

    /// The call behind the Dock's "Options → Assign To". Unlike moving a window, it works on other
    /// apps. Looked up at runtime so Huddle still launches if a macOS update removes it.
    private typealias AssignFn = @convention(c) (Int32, pid_t, UInt64) -> Int32
    private static let assign: AssignFn? = {
        guard let sky = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
              let f = dlsym(sky, "SLSProcessAssignToSpace") else { return nil }
        return unsafeBitCast(f, to: AssignFn.self)
    }()
    /// Moves all of an app's windows to `space` (also while it's hidden): assign the app to that
    /// Space, then back to "None", so no lasting assignment is left behind.
    static func moveApp(_ pid: pid_t, to space: UInt64) {
        guard let assign else { return }
        _ = assign(cid, pid, space)
        _ = assign(cid, pid, 0)
    }
    /// Spaces holding the app's normal-size windows, straight from the window server
    /// (Accessibility often can't see a window on another Space).
    static func ofApp(_ pid: pid_t) -> Set<UInt64> {
        guard let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else { return [] }
        var found = Set<UInt64>()
        for w in list where (w[kCGWindowOwnerPID as String] as? pid_t) == pid && (w[kCGWindowLayer as String] as? Int) == 0 {
            guard let id = w[kCGWindowNumber as String] as? Int, let b = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: b as CFDictionary), r.width >= 300, r.height >= 200,
                  let s = of(id) else { continue }
            found.insert(s)
        }
        return found
    }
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
    /// Presses the window's close (red) button. Works on hidden apps' windows too.
    @discardableResult
    static func close(_ w: AXUIElement) -> Bool {
        guard let b = element(w, kAXCloseButtonAttribute) else { return false }
        return AXUIElementPerformAction(b, kAXPressAction as CFString) == .success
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
    private static var fileNames: [String: String] = [:]
    static func name(_ bid: String) -> String {
        if let n = running(bid)?.localizedName { return n }
        if let n = fileNames[bid] { return n }
        guard let u = url(bid) else { return bid }
        let n = FileManager.default.displayName(atPath: u.path).replacingOccurrences(of: ".app", with: "")
        fileNames[bid] = n
        return n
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
    private static var items: [String: AXUIElement] = [:]     // Dock icon per bundle ID
    private static var scanned = Date.distantPast
    private static var dockPid: pid_t = 0

    /// Re-reads the red badge on the Dock icons of `bids` (the grouped apps). Returns true if anything
    /// changed. Finding the icons means walking the whole Dock, so that's only redone every 30 s, when
    /// the Dock restarts, or when an open app's icon is missing or gone (it just launched or quit).
    static func poll(_ bids: Set<String>) -> Bool {
        guard let dock = Apps.running("com.apple.dock") else { return false }
        let missing = bids.contains { items[$0] == nil && Apps.running($0) != nil }
        let age = Date().timeIntervalSince(scanned)
        if dock.processIdentifier != dockPid || age > 30 || (missing && age > 5) {
            dockPid = dock.processIdentifier
            scanned = Date()
            items = [:]
            for list in AX.elements(AXUIElementCreateApplication(dockPid), kAXChildrenAttribute) {
                for item in AX.elements(list, kAXChildrenAttribute) {
                    guard let url = AX.copy(item, "AXURL") as? URL, let bid = Bundle(url: url)?.bundleIdentifier else { continue }
                    items[bid] = item
                }
            }
        }
        var found: [String: String] = [:]
        for bid in bids {
            guard let item = items[bid] else { continue }
            var v: CFTypeRef?
            switch AXUIElementCopyAttributeValue(item, "AXStatusLabel" as CFString, &v) {
            case .success: if let s = v as? String { found[bid] = s }
            case .invalidUIElement: items[bid] = nil          // the icon went away; look again next time
            default: break                                    // no badge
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
    override func hitTest(_ point: NSPoint) -> NSView? { nil }   // decoration only; clicks go to what's under it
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

/// Clicking a window normally brings it to the front. For the tab bar that would put its corner-fill
/// strip over the top of the app window until the next refresh (a flicker just below the tabs), so
/// every view on the bar asks AppKit not to reorder the bar when clicked.
final class BarContent: NSView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { true }
    override func mouseDown(with event: NSEvent) { NSApp.preventWindowOrdering() }
}

// MARK: - Tab view

final class TabView: NSView, NSViewToolTipOwner {
    enum Kind { case app, name, add }
    /// Everything about a tab that can change while it's on the bar. The bar updates tabs in place
    /// with this instead of rebuilding them, so a badge or app-state change doesn't cancel a hover.
    struct State: Equatable {
        var title: String
        var dimmed = false
        var opening = false            // shows a spinner in place of the icon
        var badge: String?
        var tooltip: String?
        var canQuit = false
        var canCloseWindow = false
    }
    let kind: Kind
    let bid: String?
    var onClick: (() -> Void)?
    // Hover buttons on an app tab (quit and close window only show when `state` allows them).
    var onQuit: (() -> Void)?
    var onRemove: (() -> Void)?
    var onCloseWindow: (() -> Void)?
    var menuProvider: (() -> NSMenu)?
    var onDragBegan: ((TabView, NSPoint) -> Void)?
    var onDragMoved: ((TabView, NSPoint) -> Void)?
    var onDragEnded: ((TabView, NSPoint) -> Void)?

    var active = false { didSet { if active != oldValue { styleLabel() } } }
    var iconOnly = false {
        didSet {
            guard iconOnly != oldValue else { return }
            label.isHidden = iconOnly
            needsLayout = true
            needsDisplay = true
        }
    }
    private(set) var state: State
    private var title: String { state.title }
    private var hovering = false { didSet { if hovering != oldValue { needsDisplay = true } } }
    /// The hover buttons appear only after the pointer has rested on the tab this long, so passing over
    /// a tab can't quit, remove or close anything by accident.
    private static let buttonDelay: TimeInterval = 0.75
    private var buttonTimer: Timer?
    // The label makes room for the buttons only while they show, so tabs show more of the name otherwise.
    private var buttonsShown = false { didSet { if buttonsShown != oldValue { needsDisplay = true; needsLayout = true } } }
    private var hoveredButton: Int? { didSet { if hoveredButton != oldValue { needsDisplay = true } } }
    private let label = NSTextField(labelWithString: "")
    private let iconView = NSImageView()
    private let badgeView = BadgeView()
    private var spinner: NSProgressIndicator?
    private var tips: [NSView.ToolTipTag: String] = [:]

    private struct HoverButton { let image: NSImage?; let tip: String; let action: () -> Void }
    private static let quitImage = NSImage(systemSymbolName: "power", accessibilityDescription: "Quit")
    private static let closeImage = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close window")
    private static let removeImage = NSImage(systemSymbolName: "chevron.compact.up", accessibilityDescription: "Remove from group")   // a wide ^: lift it out
    /// Size and weight for the button symbols. Combined with the color in draw(): a configuration
    /// with only a color would replace this one, and the symbols would draw at the default size.
    private static let symbolSize = NSImage.SymbolConfiguration(pointSize: 8, weight: .bold)
    /// Left to right (the owner's order): quit, close window, remove from group.
    private var buttons: [HoverButton] {
        guard kind == .app, !iconOnly else { return [] }
        var b: [HoverButton] = []
        if state.canQuit, let onQuit { b.append(HoverButton(image: Self.quitImage, tip: "Quit \(title)", action: onQuit)) }
        if state.canCloseWindow, let onCloseWindow {
            b.append(HoverButton(image: Self.closeImage, tip: "Close \(title) window", action: onCloseWindow))
        }
        if let onRemove { b.append(HoverButton(image: Self.removeImage, tip: "Remove \(title) from group", action: onRemove)) }
        return b
    }
    private func buttonRect(_ i: Int, of n: Int) -> NSRect {
        NSRect(x: bounds.width - 21 - CGFloat(n - 1 - i) * 18, y: (bounds.height - 16) / 2, width: 16, height: 16)
    }
    /// The hover button under a point in window coordinates.
    private func button(at windowPoint: NSPoint) -> Int? {
        let p = convert(windowPoint, from: nil)
        let n = buttons.count
        return (0..<n).first { buttonRect($0, of: n).insetBy(dx: -1, dy: -3).contains(p) }
    }

    /// Width that fits the whole title (used for the group-name label).
    var fittingWidth: CGFloat { label.intrinsicContentSize.width + 20 }

    init(kind: Kind, bid: String? = nil, icon: NSImage? = nil, state: State) {
        self.kind = kind
        self.bid = bid
        self.state = state
        super.init(frame: .zero)
        if let icon {
            iconView.image = icon
            addSubview(iconView)
        }
        if kind == .app {
            badgeView.isHidden = true
            addSubview(badgeView)
        }
        label.lineBreakMode = .byTruncatingTail
        label.alignment = kind == .app ? .left : .center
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
        if kind == .app {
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
        let size: CGFloat = Prefs.style == .compact ? 11 : 12
        switch kind {
        case .app:
            label.font = .systemFont(ofSize: size, weight: active ? .semibold : .regular)
            label.textColor = state.dimmed ? .tertiaryLabelColor : (active ? .labelColor : .secondaryLabelColor)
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
        defer { updateToolTips() }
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
            let n = buttons.count
            let reserve: CGFloat = buttonsShown && n > 0 ? CGFloat(n) * 18 + 6 : 8
            label.frame = NSRect(x: x, y: (h - lh) / 2, width: max(0, bounds.width - x - reserve), height: lh)
        }
        spinner?.frame = iconView.frame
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
        if let t = state.tooltip ?? (iconOnly ? title : nil) { tips[addToolTip(rest, owner: self, userData: nil)] = t }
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
        guard !buttonsShown, buttonTimer == nil, !buttons.isEmpty else { return }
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
    private func hoverEnded() {
        buttonTimer?.invalidate()
        buttonTimer = nil
        hovering = false
        buttonsShown = false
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
        else if bounds.contains(convert(last, from: nil)) { onClick?() }
    }
    override func rightMouseDown(with event: NSEvent) {
        NSApp.preventWindowOrdering()
        // At a screen point, not tied to the bar's window (see the + button in TabBar.rebuild).
        if let m = menuProvider?() { m.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil) }
    }
}

// MARK: - Tab bar (a glass strip that sits on top of the group's window)

final class TabBar: NSPanel {
    var needsOrder = true
    weak var group: TabGroup?
    var isAnimatingIn: Bool { alphaValue > 0 && alphaValue < 1 }

    private var layoutKey = ""
    private var activeBid: String?
    private let background: NSView
    private let container = BarContent()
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
        // Rebuild only when the tabs themselves change. Everything else (running, closed window,
        // opening, badge) updates the tabs in place, so a hover or click in progress isn't lost.
        let key = Prefs.style.rawValue + "|" + (g.title ?? "") + "|" + g.members.joined(separator: ",")
        if key != layoutKey {
            layoutKey = key
            rebuild(g)
            return
        }
        for t in tabViews { if let bid = t.bid { t.apply(Self.state(of: bid, in: g)) } }
        if g.activeBid != activeBid { setActive(g.activeBid, animated: true) }
    }

    private static func state(of bid: String, in g: TabGroup) -> TabView.State {
        let running = Apps.running(bid) != nil
        let windowless = running && g.windowless.contains(bid)
        let name = Apps.name(bid)
        let opening = g.opening == bid
        let tip = opening ? "Opening \(name)…"
            : !running ? "\(name) isn't open. Click to open it."
            : windowless ? "\(name) has no open window. Click to reopen it." : nil
        return TabView.State(title: name, dimmed: !running || windowless, opening: opening, badge: DockBadges.current[bid],
                             tooltip: tip, canQuit: running, canCloseWindow: running && !windowless)
    }

    private func rebuild(_ g: TabGroup) {
        tabViews.forEach { $0.removeFromSuperview() }
        nameView?.removeFromSuperview()
        plusView?.removeFromSuperview()
        tabViews = []
        nameView = nil

        if let title = g.title {
            let n = TabView(kind: .name, state: .init(title: title, tooltip: "Click to rename this group"))
            n.onClick = { [weak g] in if let g { Huddle.shared.rename(g) } }
            n.menuProvider = { [weak g] in g.map { Huddle.shared.tabMenu($0, $0.active) } ?? NSMenu() }
            container.addSubview(n)
            nameView = n
        }
        for bid in g.members {
            let t = TabView(kind: .app, bid: bid, icon: Apps.icon(bid), state: Self.state(of: bid, in: g))
            t.active = bid == g.activeBid
            t.onClick = { [weak g] in
                guard let g, let i = g.members.firstIndex(of: bid) else { return }
                Huddle.shared.switchTo(g, i, activate: true)
            }
            t.onRemove = { [weak g] in if let g { Huddle.shared.remove(bid, from: g) } }
            t.onQuit = { [weak g] in if let g { Huddle.shared.quit(bid, in: g) } }
            t.onCloseWindow = { [weak g] in if let g { Huddle.shared.closeWindow(bid, in: g) } }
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
        let plus = TabView(kind: .add, state: .init(title: "+", tooltip: "Add an app to this group"))
        plus.onClick = { [weak g, weak plus] in
            guard let g, let plus, let window = plus.window else { return }
            // Pop up at a screen point rather than in the bar's window: a menu tied to the bar's window
            // raises the bar above the app window while it opens (a flicker under the tabs).
            let p = window.convertPoint(toScreen: plus.convert(NSPoint.zero, to: nil))
            Huddle.shared.addMenu(g).popUp(positioning: nil, at: p, in: nil)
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
    func invalidate() { layoutKey = "" }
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
    var observedBid: String?
    var activeWID: CGWindowID?
    var dragging = false           // bar is hidden while the window is dragged/resized
    var dragStart: CGRect?         // window frame when the mouse went down
    var revealed = false           // auto-hide: bar currently shown
    var lastHover = Date.distantPast
    var revealUntil = Date.distantPast
    var liveUntil = Date.distantPast   // position the bar from the live (window server) frame until then
    var opening: String?           // app being opened for this group; shown once its window exists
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
        observedBid = nil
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
        _ = DockBadges.poll(Set(groups.flatMap(\.members)))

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
        // Everything else: 5×/s, with most work done less often (see slowTick). What has to happen at
        // once comes from notifications instead: app activation, hide/unhide, Space changes, and the
        // active window being moved, resized, closed or minimized.
        let timer = Timer(timeInterval: 0.2, repeats: true) { _ in Huddle.shared.slowTick() }
        timer.tolerance = 0.05          // lets macOS batch this wakeup with others
        RunLoop.main.add(timer, forMode: .common)
        updateFastTimer()

        if trusted { restoreGroups() }
    }

    /// 20×/s, but only while something needs it: auto-hide (watching for the pointer at a window's top
    /// edge), or no display link (then drags are followed here).
    private var fastTimer: Timer?
    private func updateFastTimer() {
        let want = Prefs.autoHide || displayLink == nil
        guard want != (fastTimer != nil) else { return }
        fastTimer?.invalidate()
        fastTimer = nil
        guard want else { return }
        let t = Timer(timeInterval: 1.0 / 20, repeats: true) { _ in Huddle.shared.fastTick() }
        t.tolerance = 0.01
        RunLoop.main.add(t, forMode: .common)
        fastTimer = t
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

    private func fastTick() {
        if displayLink == nil { trackDrags(mouseDown: NSEvent.pressedMouseButtons != 0) }
        if Prefs.autoHide, trusted { updateAutoHide() }
    }

    /// Runs 5×/s. Mostly a safety net: the notifications handle the moments you'd notice.
    private func slowTick() {
        tick += 1
        if tick % 10 == 0 {                                         // every 2 s
            let was = trusted
            trusted = AXIsProcessTrusted()
            if trusted && !was { restoreGroups() }
        }
        updateHotKeys()
        guard trusted, !groups.isEmpty else { return }
        var all = tick % 5 == 0                                     // every group once a second
        if tick % 8 == 0, DockBadges.poll(Set(groups.flatMap(\.members))) { all = true }   // unread badges, every 1.6 s
        // Windows closed in the background, every 5 s. (Closing the window you're looking at is
        // caught the moment it happens; see windowGone.)
        if tick % 25 == 0 { updateWindowless() }
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        // The group you're using refreshes every tick (5×/s); the others once a second.
        let busy = groups.filter { all || $0.activeBid == front || front == me }
        if !busy.isEmpty {
            let order = Screens.windowOrder()
            for g in busy { refresh(g, order: order) }
        }
        if tick % 5 == 0 { syncHiddenFrames() }
        if tick % 20 == 0 { save() }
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

    /// Subscribes to the group's active window: moved or resized (keep the bar on it), and closed or
    /// minimized (react now instead of on the next refresh).
    private func observe(_ g: TabGroup, _ w: AXUIElement, bid: String, pid: pid_t) {
        if let o = g.observedWindow, CFEqual(o, w) { return }
        g.stopObserving()
        var obs: AXObserver?
        let created = AXObserverCreate(pid, { _, _, note, refcon in
            guard let refcon else { return }
            let g = Unmanaged<TabGroup>.fromOpaque(refcon).takeUnretainedValue()
            switch note as String {
            case kAXUIElementDestroyedNotification, kAXWindowMiniaturizedNotification: Huddle.shared.windowGone(g)
            default: Huddle.shared.windowChanged(g)
            }
        }, &obs)
        guard created == .success, let obs else { return }
        let ref = Unmanaged.passUnretained(g).toOpaque()
        for n in [kAXMovedNotification, kAXResizedNotification, kAXUIElementDestroyedNotification, kAXWindowMiniaturizedNotification] {
            AXObserverAddNotification(obs, w, n as CFString, ref)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
        g.observer = obs
        g.observedWindow = w
        g.observedBid = bid
    }

    /// The active tab's window was just closed (e.g. ⌘W or its red button) or minimized. If the app
    /// has no window left, switch to the nearest tab right away, like closing a browser tab. The
    /// refresh loop would get there too, but only after a visible gap.
    func windowGone(_ g: TabGroup) {
        guard let bid = g.observedBid else { return }      // whose window it was, as of the notification
        // Let the app finish closing the window before asking it what's left.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [self] in
            guard groups.contains(where: { $0 === g }), g.activeBid == bid, g.observedBid == bid,
                  let app = Apps.running(bid), !app.isHidden else { return }
            g.stopObserving()
            if let w = g.windows[bid], !AX.isUsable(w) { g.windows[bid] = nil }
            // Mid-switch, just launched (splash screens come and go), or the app has another window
            // (or the one minimized): the normal refresh handles it.
            guard Date() > suppressUntil, Date() > g.placingUntil, !isLaunching(app),
                  !AX.hasAnyWindow(pid: app.processIdentifier) else { refreshAll(); return }
            g.windowlessSince = nil
            g.windowless.insert(bid)
            if let next = nearestTab(g, to: g.active) { switchTo(g, next, activate: app.isActive) } else { refreshAll() }
        }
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
            let live = clamped == f && Date() < g.liveUntil ? g.activeWID.flatMap(Screens.liveBounds) : nil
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
                g.liveUntil = Date().addingTimeInterval(0.5)     // AX can lag behind for a moment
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
        observe(g, w, bid: bid, pid: app.processIdentifier)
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
        // Position from the Accessibility frame. The window server's live frame is only used just
        // after a drag, when AX can lag. During a Space switch the live frame includes the slide
        // offset, which macOS also applies to the bar (it's on the same Space), so following it made
        // the bar trail behind the window and pop in at the end.
        let live = Date() < g.liveUntil ? Screens.liveBounds(wid) : nil
        let overlay = bar.position(above: live ?? f)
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
        if let next = nearestTab(g, to: g.active) { switchTo(g, next, activate: app.isActive) } else { g.bar.update(g) }
    }

    /// The closest tab to `i` whose app is open and has a window.
    private func nearestTab(_ g: TabGroup, to i: Int) -> Int? {
        g.members.indices
            .filter { $0 != i && Apps.running(g.members[$0]) != nil && !g.windowless.contains(g.members[$0]) }
            .min { abs($0 - i) < abs($1 - i) }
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
        if g.opening != nil { g.opening = nil; g.bar.update(g) }     // a new switch cancels a pending open
        if let app = Apps.running(g.members[index]), !isLaunching(app), hasWindow(app) {
            show(g, index, app, activate: activate)
        } else {
            open(g, index, activate: activate)
        }
    }

    /// Shows a tab whose app is open with a window: unhide it, put it in the frame, hide the others.
    private func show(_ g: TabGroup, _ index: Int, _ app: NSRunningApplication, activate: Bool) {
        let previous = g.active
        // Work out the group's Space before anything changes (from the window it's showing now).
        let home = activate ? space(of: g) : nil
        g.active = index
        g.revealUntil = Date().addingTimeInterval(1.2)    // auto-hide: flash the bar so you see the switch
        let bid = g.members[index]
        suppressUntil = Date().addingTimeInterval(0.5)
        switchTarget = bid
        g.bar.update(g)
        if let home { bring(app, g, to: home) }
        if app.isHidden { app.unhide() }
        place(g, app, previous: previous, attempts: 15, activate: activate)
        save()
    }

    // MARK: Opening an app that isn't open (or has no window)

    private func isLaunching(_ app: NSRunningApplication) -> Bool {
        app.launchDate.map { Date().timeIntervalSince($0) < 10 } ?? false
    }

    /// Whether the app has a window anywhere. (AX can miss a window on another Space, so the window
    /// server gets a say too.)
    private func hasWindow(_ app: NSRunningApplication) -> Bool {
        AX.hasAnyWindow(pid: app.processIdentifier) || !Spaces.ofApp(app.processIdentifier).isEmpty
    }

    /// The app's real window: main or not, at least 400×300 (so never a splash screen or panel).
    private func bigWindow(_ app: NSRunningApplication) -> AXUIElement? {
        let pid = app.processIdentifier
        for w in [AX.mainWindow(pid: pid), AX.anyWindow(pid: pid)].compactMap({ $0 }) {
            if let f = AX.frame(w), f.width >= 400, f.height >= 300 { return w }
        }
        return nil
    }

    /// Opens a tab's app in the background (or asks it for a window, like clicking its Dock icon) and
    /// switches to it once its window exists. Until then the current tab stays on screen and the tab
    /// shows a spinner. Switching straight away made the bar vanish and jump between tabs while the
    /// app started up.
    private func open(_ g: TabGroup, _ index: Int, activate: Bool) {
        let bid = g.members[index]
        let app = Apps.running(bid)
        g.opening = bid
        g.bar.update(g)
        // An app that's still starting up (e.g. opened from the Dock) makes its own window.
        if app.map(isLaunching) != true { request(bid, visibly: false) }
        waitForWindow(g, bid, activate: activate, since: Date(), retried: false)
    }

    /// Launches the app, or sends a running one a "reopen" (what a Dock click does, which makes most
    /// apps open their main window). In the background it launches hidden, so its window can be put
    /// in the group's frame before you see it.
    private func request(_ bid: String, visibly: Bool) {
        let running = Apps.running(bid)
        guard let url = running?.bundleURL ?? Apps.url(bid) else { return }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = visibly
        cfg.hides = !visibly && running == nil
        NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, _ in }
    }

    private func waitForWindow(_ g: TabGroup, _ bid: String, activate: Bool, since start: Date, retried: Bool) {
        guard g.opening == bid, groups.contains(where: { $0 === g }) else { return }     // cancelled
        let app = Apps.running(bid)
        if let app, let w = bigWindow(app) {
            g.opening = nil
            g.windows[bid] = w
            g.windowless.remove(bid)
            if let f = g.frame, AX.frame(w) != f { AX.setFrame(w, f) }     // usually while it's still hidden
            if let i = g.members.firstIndex(of: bid) { show(g, i, app, activate: activate) }
            return
        }
        let waited = Date().timeIntervalSince(start)
        // Some apps don't make a window while hidden. If nothing shows up, ask again in the open.
        var retried = retried
        if !retried, waited > (app.map(isLaunching) == true ? 4 : 1.5) {
            retried = true
            request(bid, visibly: true)
        }
        guard waited < 20 else { g.opening = nil; g.bar.update(g); return }    // give up; the tab stays dim
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            self.waitForWindow(g, bid, activate: activate, since: start, retried: retried)
        }
    }

    /// The Space a group is on: where its current tab's window is, else the Space you're looking at.
    private func space(of g: TabGroup) -> UInt64 {
        if let wid = g.activeWID, let s = Spaces.of(Int(wid)) { return s }
        return Spaces.active
    }

    /// If the tab's window is on another Space, moves the app's windows onto the group's Space before
    /// it's shown. Otherwise macOS would jump to that Space. Only done when you switch tabs yourself
    /// (click, ⌘J/⌘K, menus): after a ⌘Tab, macOS has already taken you to the app's Space.
    private func bring(_ app: NSRunningApplication, _ g: TabGroup, to space: UInt64) {
        let pid = app.processIdentifier
        // Usually the window this tab showed last is known (hidden apps' windows are visible to AX).
        if let bid = app.bundleIdentifier, let w = g.windows[bid], let wid = AX.windowID(w), let s = Spaces.of(Int(wid)) {
            if s != space { Spaces.moveApp(pid, to: space) }
            return
        }
        let spaces = Spaces.ofApp(pid)
        if !spaces.isEmpty && !spaces.contains(space) { Spaces.moveApp(pid, to: space) }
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
                self.whenCovered.removeValue(forKey: other)?()     // close its window / quit it, now that it's covered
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

    // MARK: Tab buttons (quit, close window)

    /// Things to do to an app once a tab switch has put another app in front of it, so its window
    /// never vanishes with nothing in its place. Keyed by bundle ID; run by hideOthers.
    private var whenCovered: [String: () -> Void] = [:]

    /// Runs `action` on a tab's app. If it's the tab you're on, the nearest tab is shown first.
    private func whenSwitchedAway(from bid: String, in g: TabGroup, _ action: @escaping () -> Void) {
        guard g.activeBid == bid, let i = g.members.firstIndex(of: bid), let next = nearestTab(g, to: i) else {
            action()
            return
        }
        whenCovered[bid] = action
        switchTo(g, next, activate: true)
        // If the switch never completes (the other app never shows a window), do it anyway.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.whenCovered.removeValue(forKey: bid)?() }
    }

    /// Closes the tab's window, like its red button. The app keeps running and the tab dims
    /// (click it to reopen the window).
    func closeWindow(_ bid: String, in g: TabGroup) {
        guard let app = Apps.running(bid) else { return }
        let pid = app.processIdentifier
        // The window this tab shows; otherwise the app's main window. Never a small panel.
        var w = g.windows[bid].flatMap { AX.frame($0) != nil ? $0 : nil }
        if w == nil, let any = AX.mainWindow(pid: pid) ?? AX.anyWindow(pid: pid), let f = AX.frame(any),
           f.width >= 400, f.height >= 300 { w = any }
        guard let w, AX.element(w, kAXCloseButtonAttribute) != nil else { NSSound.beep(); return }
        whenSwitchedAway(from: bid, in: g) {
            AX.close(w)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self.updateWindowless() }   // dim the tab
        }
    }

    /// Quits the tab's app (like ⌘Q). It stays in the group as a dimmed tab; click it to open it again.
    func quit(_ bid: String, in g: TabGroup) {
        guard let app = Apps.running(bid) else { return }
        whenSwitchedAway(from: bid, in: g) { app.terminate() }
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
            if g.opening == bid {
                // Being opened for its tab: waitForWindow switches to it once its window exists.
            } else if switching, let t = switchTarget, t != bid, g.members.contains(t) {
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
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.tuckIn(g, app, attempts: 20) }
    }

    private func tuckIn(_ g: TabGroup, _ app: NSRunningApplication, attempts: Int) {
        guard let bid = app.bundleIdentifier, !app.isTerminated, groups.contains(where: { $0 === g }),
              g.activeBid != bid, g.opening != bid,     // being opened for its tab: waitForWindow handles it
              !app.isActive else { return }   // if it came forward, it's the active tab now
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
        updateFastTimer()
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
        let name = Apps.name(bid), running = Apps.running(bid) != nil
        if running && !g.windowless.contains(bid) {
            m.addItem(ActionItem("Close \(name) Window") { [weak g] in if let g { Huddle.shared.closeWindow(bid, in: g) } })
        }
        if running { m.addItem(ActionItem("Quit \(name)") { [weak g] in if let g { Huddle.shared.quit(bid, in: g) } }) }
        m.addItem(ActionItem("Remove \(name) from Group") { [weak g] in if let g { Huddle.shared.remove(bid, from: g) } })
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
