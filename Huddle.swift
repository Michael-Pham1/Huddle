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

/// Where a group shows its tabs: the bar on top, or a sidebar on the window's left or right.
enum TabPlacement: String {
    case top, left, right
    var isSide: Bool { self != .top }
}

/// How a hidden bar or sidebar appears with Auto-Hide on.
enum RevealStyle: String { case fade, slide }
/// What's behind the tabs: Liquid Glass, or a solid color you pick.
enum BarBackground: String { case glass, color }

enum Prefs {
    static var style: BarStyle {
        // Standard only now (the owner dropped Compact from the menu); a saved "compact" is ignored.
        get { .standard }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "barStyle") }
    }
    /// The bar floats over the window's top edge and only shows when the pointer touches it.
    static var autoHide: Bool {
        get { UserDefaults.standard.bool(forKey: "autoHide") }
        set { UserDefaults.standard.set(newValue, forKey: "autoHide") }
    }
    static var revealStyle: RevealStyle {
        get { RevealStyle(rawValue: UserDefaults.standard.string(forKey: "revealStyle") ?? "") ?? .fade }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "revealStyle") }
    }
    /// The active-tab highlight slides to the new tab (on by default).
    static var animateTabs: Bool {
        get { UserDefaults.standard.object(forKey: "animateTabs") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "animateTabs") }
    }
    static var background: BarBackground {
        get { BarBackground(rawValue: UserDefaults.standard.string(forKey: "barBackground") ?? "") ?? .glass }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "barBackground") }
    }
    /// The solid background's color as #RRGGBB, or #RRGGBBAA when it's see-through.
    static var backgroundHex: String {
        get { UserDefaults.standard.string(forKey: "barColor") ?? "#1E1E1E" }
        set { UserDefaults.standard.set(newValue, forKey: "barColor") }
    }
}

extension NSColor {
    /// "#RGB", "#RRGGBB" or "#RRGGBBAA" (the # is optional).
    convenience init?(hex: String) {
        var h = hex.trimmingCharacters(in: .whitespaces).uppercased()
        if h.hasPrefix("#") { h.removeFirst() }
        if h.count == 3 { h = h.map { "\($0)\($0)" }.joined() }
        guard h.count == 6 || h.count == 8, let v = UInt64(h, radix: 16) else { return nil }
        let a = h.count == 8 ? CGFloat(v & 0xFF) / 255 : 1
        let rgb = h.count == 8 ? v >> 8 : v
        self.init(srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255, green: CGFloat((rgb >> 8) & 0xFF) / 255,
                  blue: CGFloat(rgb & 0xFF) / 255, alpha: a)
    }
    var hexString: String {
        let c = usingColorSpace(.sRGB) ?? self
        func b(_ x: CGFloat) -> Int { Int((max(0, min(1, x)) * 255).rounded()) }
        var s = String(format: "#%02X%02X%02X", b(c.redComponent), b(c.greenComponent), b(c.blueComponent))
        if c.alphaComponent < 0.999 { s += String(format: "%02X", b(c.alphaComponent)) }
        return s
    }
    /// Dark enough that light text reads better on it.
    var isDark: Bool {
        let c = usingColorSpace(.sRGB) ?? self
        return 0.299 * c.redComponent + 0.587 * c.greenComponent + 0.114 * c.blueComponent < 0.55
    }
}

/// The bar's background when it's a solid color (Tab Bar → Tab Background → Color…).
final class SolidBackground: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// The narrowest each app lets its window get, learned per bundle ID (split view never squeezes a
/// side below it). Saved in UserDefaults `minWidths`.
enum MinWidths {
    private static var all: [String: Double] {
        get { UserDefaults.standard.dictionary(forKey: "minWidths") as? [String: Double] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: "minWidths") }
    }
    /// 0 when not known yet.
    static func of(_ bid: String) -> CGFloat { CGFloat(all[bid] ?? 0) }
    static func set(_ bid: String, _ w: CGFloat) {
        guard abs(of(bid) - w) >= 1 else { return }
        all[bid] = Double(w.rounded())
    }
}

/// Height of the tab strip. Tabs are 6 pt shorter (30 pt standard, 23 compact), tall enough to hit easily.
var barHeight: CGFloat { Prefs.style == .compact ? 29 : 36 }
/// Tabs (and their highlight) are rectangles with rounded corners.
var tabRadius: CGFloat { Prefs.style == .compact ? 6 : 8 }
/// Space kept free above each group window for the tab strip (none when it auto-hides over the window).
var reservedSpace: CGFloat { Prefs.autoHide ? 0 : barHeight }
/// How far the bar extends down *behind* the app window, filling in its rounded top corners.
/// (It used to reach 40 pt behind the window; the bar now sits above every app window, so it can't.)
var cornerFill: CGFloat { 0 }
/// How round app windows' corners are (macOS doesn't say for another app's window). The bar's glass
/// reaches this far over the window and fills just the sliver outside the window's rounded corner, next to
/// the tabs (see TabBar.updateCornerMask).
let windowCorner: CGFloat = 16

/// Sidebar widths. Below `sidebarMinNamed` a resize snaps to the icons-only strip.
let sidebarIconsOnly: CGFloat = 52
let sidebarMinNamed: CGFloat = 110
let sidebarMax: CGFloat = 360
/// Sidebar rows show the window's title on a second line only when the sidebar is wider than this.
let sidebarMinTitles: CGFloat = 160
/// The docked sidebar's panel always reaches this far from its outer edge (the widest sidebar plus the
/// corner fill). The part past the sidebar's width sits behind the window, so widening the sidebar by
/// dragging the window's edge reveals glass that's already there.
let sidebarReach: CGFloat = sidebarMax + 40
/// An icons-only sidebar grows to this width, over the window, while the pointer rests on it.
/// That's the titles width plus a column for the tab buttons (⏻ × ↗, 18 pt each), so they sit beside the
/// names and titles instead of over them.
let tabButtonColumn: CGFloat = 3 * 18 + 6
let sidebarExpanded: CGFloat = sidebarMinTitles + tabButtonColumn

/// Space kept free next to a group's window for its tabs (above it, or beside it for a sidebar).
struct Room: Equatable {
    var top: CGFloat = 0
    var left: CGFloat = 0
    var right: CGFloat = 0
}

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
    /// Moves (and if needed shrinks) a window frame so its tabs fit next to it on its screen.
    static func roomForBar(_ r: CGRect, _ room: Room) -> CGRect {
        guard let visible = visibleAX(for: r) else { return r }
        var f = r
        let minTop = visible.minY + room.top
        if f.minY < minTop { f.origin.y = minTop }
        if f.maxY > visible.maxY { f.size.height = max(200, visible.maxY - f.minY) }
        let minX = visible.minX + room.left, maxX = visible.maxX - room.right
        if f.width > maxX - minX { f.size.width = max(200, maxX - minX) }
        if f.minX < minX { f.origin.x = minX }
        if f.maxX > maxX { f.origin.x = max(minX, maxX - f.width) }
        return f
    }
    /// Keeps a window clear of its tabs: its top edge below the tab bar, or its edge next to a sidebar
    /// out of the sidebar's space. If that edge was being dragged (the size changed and the opposite
    /// edge stayed put), the opposite edge is kept; otherwise the window shifts.
    static func clampBelowBar(_ f: CGRect, previous: CGRect?, room: Room) -> CGRect {
        guard let v = visibleAX(for: f) else { return f }
        var r = f
        let top = v.minY + room.top
        if r.minY < top - 0.5 {
            if let p = previous, abs(p.height - f.height) > 0.5, abs(p.maxY - f.maxY) < 1 {
                r.origin.y = top
                r.size.height = max(100, f.maxY - top)
            } else {
                r.origin.y = top
                if r.maxY > v.maxY { r.size.height = max(200, v.maxY - top) }
            }
        }
        let left = v.minX + room.left
        if room.left > 0, r.minX < left - 0.5 {
            if let p = previous, abs(p.width - f.width) > 0.5, abs(p.maxX - f.maxX) < 1 {
                r.origin.x = left
                r.size.width = max(200, f.maxX - left)
            } else {
                r.origin.x = left
                if r.maxX > v.maxX { r.size.width = max(200, v.maxX - left) }
            }
        }
        let right = v.maxX - room.right
        if room.right > 0, r.maxX > right + 0.5 {
            if let p = previous, abs(p.width - f.width) > 0.5, abs(p.minX - f.minX) < 1 {
                r.size.width = max(200, right - f.minX)
            } else {
                r.origin.x = right - r.width
                if r.minX < v.minX { r.origin.x = v.minX; r.size.width = max(200, right - v.minX) }
            }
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
    /// Normal-level windows on screen, front to back, with their frames (window server, AX coordinates).
    static func windowStack() -> [(id: CGWindowID, pid: pid_t, frame: CGRect)] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        return list.compactMap { w in
            guard (w[kCGWindowLayer as String] as? Int) == 0, let id = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let d = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: d) else { return nil }
            return (id, pid, r)
        }
    }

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
        let config = NSImage.SymbolConfiguration(pointSize: Prefs.style == .compact ? 11 : 12, weight: .medium)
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

// MARK: - Tab view

final class TabView: NSView, NSViewToolTipOwner {
    enum Kind { case app, name, add }
    /// Everything about a tab that can change while it's on the bar. The bar updates tabs in place
    /// with this instead of rebuilding them, so a badge or app-state change doesn't cancel a hover.
    struct State: Equatable {
        var title: String
        var subtitle: String?          // sidebar rows: the window's title, on a second line
        var dimmed = false
        var opening = false            // shows a spinner in place of the icon
        var badge: String?
        var tooltip: String?
        var canQuit = false
        var canCloseWindow = false
    }
    let kind: Kind
    let bid: String?
    /// A row in a sidebar (icon, name over the window's title) instead of a tab on the top bar.
    let vertical: Bool
    var onClick: (() -> Void)?
    var onOptionClick: (() -> Void)?       // ⌥-click: split view
    // Hover buttons on an app tab (quit and close window only show when `state` allows them).
    var onQuit: (() -> Void)?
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
    private let subLabel = NSTextField(labelWithString: "")
    private let iconView = NSImageView()
    private let badgeView = BadgeView()
    private var spinner: NSProgressIndicator?
    private var tips: [NSView.ToolTipTag: String] = [:]

    private struct HoverButton { let image: NSImage?; let tip: String; let action: () -> Void }
    private static let quitImage = NSImage(systemSymbolName: "power", accessibilityDescription: "Quit")
    private static let closeImage = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close window")
    private static let removeImage = NSImage(systemSymbolName: "arrow.up.right.square", accessibilityDescription: "Remove from group")   // pop it out of the group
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

    init(kind: Kind, bid: String? = nil, icon: NSImage? = nil, vertical: Bool = false, state: State) {
        self.kind = kind
        self.bid = bid
        self.vertical = vertical
        self.state = state
        super.init(frame: .zero)
        if let icon {
            iconView.image = icon
            iconView.imageScaling = .scaleProportionallyUpOrDown     // the 16 pt app icons draw at 20 pt in a sidebar
            iconView.contentTintColor = .secondaryLabelColor          // only affects symbols (the Add App row's +)
            addSubview(iconView)
        }
        if kind == .app {
            badgeView.isHidden = true
            addSubview(badgeView)
            subLabel.lineBreakMode = .byTruncatingTail
            subLabel.isHidden = true
            addSubview(subLabel)
        }
        label.lineBreakMode = .byTruncatingTail
        label.alignment = kind == .app || vertical ? .left : .center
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
            label.textColor = state.dimmed ? .tertiaryLabelColor : (active || shown ? .labelColor : .secondaryLabelColor)
            subLabel.font = .systemFont(ofSize: Prefs.style == .compact ? 10 : 10.5)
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
        let compact = Prefs.style == .compact
        guard kind == .app else {
            if vertical && kind == .add {
                // "+ Add App", lined up with the rows' icons and names. Icons only: just the +.
                // The + stays small, centred where the rows' (bigger) icons sit, so "Add App" lines up with
                // the app names.
                let s: CGFloat = compact ? 16 : 20, slot: CGFloat = compact ? 20 : 26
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
        // Sidebar rows: a 26 pt icon (20 compact) next to the name. Icons only: the icon fills most of the row
        // (≈38 × 40), not just the middle.
        let strip = vertical && iconStrip > 0 && !iconOnly
        let s: CGFloat = vertical ? (iconOnly ? min(bounds.width, h) - (compact ? 8 : 10)
                                   : strip ? min(iconStrip, h) - (compact ? 8 : 10) : (compact ? 20 : 26)) : (h >= 22 ? 16 : 14)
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
        let full = state.subtitle.map { "\(title) — \($0)" } ?? title      // icons only: name and window title
        // Icons only, or a narrow sidebar with no room for the title: the tooltip has it.
        let hidden = iconOnly || (vertical && !showsSubtitle && state.subtitle != nil)
        if let t = state.tooltip ?? (hidden ? full : nil) { tips[addToolTip(rest, owner: self, userData: nil)] = t }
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
        // At a screen point, not tied to the bar's window (see the + button in TabBar.rebuild).
        if let m = menuProvider?() { m.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil) }
    }
}

// MARK: - Tab bar (a glass strip that sits on top of the group's window)

final class TabBar: NSPanel, NSTextFieldDelegate {
    var needsOrder = true
    weak var group: TabGroup?
    var isAnimatingIn: Bool { alphaValue > 0 && alphaValue < 1 }

    private var layoutKey = ""
    private var activeBid: String?
    private var pair: [String] = []          // the group's split (left, right), if any
    private var pairLive = false             // both sides are on screen
    private var background: NSView              // the glass (or solid color); it can slide within the panel (Auto-Hide → Slide)
    private let root = BarContent()              // the panel's content: clear, holds the glass
    private let container: BarContent
    private let highlight = FillView()
    private let pairOutline = FillView()     // joins a split's two tabs while another tab is showing
    private var nameView: TabView?
    private var tabViews: [TabView] = []
    private var plusView: TabView?
    private var tabsStartX: CGFloat = 0
    private var tabW: CGFloat = 0
    private let gap: CGFloat = 2
    // Sidebar (vertical) layout
    private(set) var placement: TabPlacement = .top
    private(set) var sideWidth: CGFloat = 200
    private var vertical: Bool { placement.isSide }
    private var rowX: CGFloat = 0, rowW: CGFloat = 0
    private var rowH: CGFloat = 40
    private var tabsTop: CGFloat = 0           // the first row's top edge (container coordinates, y up)
    private var overlayMode = false
    private var dropOverlay: FillView?
    /// Where the glass sits in the panel when the bar shows, and where it slides to when it hides (just
    /// outside the panel, which clips it: off the window's top edge, or off its side for a sidebar card).
    /// A faint line on the window's edge while a floating sidebar is hidden, so you know it's there.
    private let hint = FillView()
    private var glassShown = NSRect.zero
    private var glassHidden = NSRect.zero
    private(set) var revealed = true
    /// Stacked above its window(s): floating over them (Auto-Hide, or a split in a sidebar group), or
    /// expanded on hover.
    var floatsAbove: Bool { overlayMode || expanding }
    // Hover to expand: an icons-only sidebar grows to `sidebarExpanded` over the window while the pointer
    // rests on it. `expanding` = laid out for it (from the first frame out to the last frame back in);
    // the glass is then `hoverW` wide and the panel floats above the window.
    private let hoverZone = HoverZone()
    private let nameDivider = FillView()     // expanded: the line between the last row and the group's name
    private var nameField: NSTextField?      // renaming the group in place, over its name
    private let nameBox = FillView()         // the field's rounded background, with room around the text
    /// At the sidebar's bottom: set its width to icons only, the narrowest with names, or the narrowest with
    /// window titles. Stacked in the icons-only strip, side by side otherwise.
    private let sizeButtons = [
        SidebarSizeButton(symbol: "square.grid.2x2", width: sidebarIconsOnly, tip: "Icons only"),
        SidebarSizeButton(symbol: "text.alignleft", width: sidebarMinTitles, tip: "Names and window titles"),
    ]
    private var expanding = false
    private var hoverW: CGFloat = 0
    private var expandTarget: CGFloat = 0
    private var animFrom: CGFloat = 0
    private var animStart: CFTimeInterval = 0
    private var expandLink: CADisplayLink?
    private var expandWork: DispatchWorkItem?
    private var outsideSince: CFTimeInterval?
    private var docked = false
    private var lastWindowFrame: CGRect?
    /// The width the sidebar shows at: its own, or wider while expanded on hover.
    private var shownWidth: CGFloat { expanding ? max(sideWidth, hoverW) : sideWidth }

    private static func makeGlass(_ container: NSView, radius: CGFloat) -> NSView {
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()          // native Liquid Glass
            glass.style = .regular
            glass.cornerRadius = radius
            glass.contentView = container
            return glass
        }
        let fx = NSVisualEffectView()
        fx.material = .titlebar
        fx.blendingMode = .behindWindow
        fx.state = .active
        fx.maskImage = TabBar.roundedMask(radius: radius)
        fx.addSubview(container)
        return fx
    }

    init() {
        let c = BarContent()
        container = c
        background = Self.makeGlass(c, radius: 12)
        super.init(contentRect: NSRect(x: 0, y: 0, width: 400, height: barHeight + cornerFill),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        // Above every app window, always, and never re-levelled: activating an app lifts its windows over
        // everything at the normal level, which made floating tabs flicker under the new tab. (Changing a
        // glass panel's level makes the glass re-render; see AGENTS.md.)
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = true
        acceptsMouseMovedEvents = true
        // .transient keeps the bar out of Mission Control. Its Space is set explicitly (see Spaces).
        collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        // The glass is a subview, not the content view, so it can move while the panel stays put (moving
        // the panel itself every frame is what made the bar jumpy before).
        contentView = root
        root.addSubview(background)
        background.frame = root.bounds
        hint.color = NSColor.labelColor.withAlphaComponent(0.25)
        hint.radius = 1.5
        hint.alphaValue = 0
        root.addSubview(hint)
        hoverZone.onHover = { [weak self] in self?.hoverBegan() }
        hoverZone.onExit = { [weak self] in
            guard let self, !self.expanding else { return }
            self.expandWork?.cancel()
            self.expandWork = nil       // left as a cancelled item, it blocked every later hover
        }
        root.addSubview(hoverZone)
        nameDivider.color = NSColor.labelColor.withAlphaComponent(0.15)
        nameDivider.isHidden = true
        container.addSubview(nameDivider)
        for b in sizeButtons {
            b.isHidden = true
            b.onClick = { [weak self] w in
                guard let g = self?.group else { return }
                Huddle.shared.setSidebarWidth(g, w)
            }
            container.addSubview(b)
        }
        container.autoresizingMask = [.width, .height]
        // The current tab: a clearly lighter fill with a faint edge, so it stands out from the others.
        highlight.color = NSColor.labelColor.withAlphaComponent(0.24)
        highlight.borderColor = NSColor.labelColor.withAlphaComponent(0.18)
        highlight.borderWidth = 1
        pairOutline.borderColor = NSColor.labelColor.withAlphaComponent(0.2)
        pairOutline.borderWidth = 1
        pairOutline.isHidden = true
        container.addSubview(pairOutline)
        container.addSubview(highlight)
        if Prefs.background != .glass { applyBackground() }
    }
    /// Only while the group's name is being edited in place (it needs the keyboard). The panel stays
    /// non-activating, so the group's app stays the active app.
    override var canBecomeKey: Bool { nameField != nil }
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

    private var cornerRadius: CGFloat = 12
    private func setCornerRadius(_ r: CGFloat) {
        cornerRadius = r
        if #available(macOS 26.0, *), let glass = background as? NSGlassEffectView {
            glass.cornerRadius = r
        } else if let fx = background as? NSVisualEffectView {
            fx.maskImage = TabBar.roundedMask(radius: r)
        } else {
            background.layer?.cornerRadius = r
        }
    }

    /// Liquid Glass or a solid color (Prefs.background). Swaps the view behind the tabs in place, keeping
    /// its frame and fade, and picks light or dark text to suit a solid color.
    func applyBackground() {
        let solid = Prefs.background == .color
        let color = NSColor(hex: Prefs.backgroundHex) ?? NSColor(white: 0.12, alpha: 1)
        if solid != (background is SolidBackground) {
            let old = background
            let new: NSView = solid ? SolidBackground() : Self.makeGlass(container, radius: cornerRadius)
            if solid { new.addSubview(container) }
            new.frame = old.frame
            new.alphaValue = old.alphaValue
            root.addSubview(new, positioned: .below, relativeTo: old)
            old.removeFromSuperview()
            background = new
            container.frame = new.bounds
            setCornerRadius(cornerRadius)
        }
        background.layer?.backgroundColor = solid ? color.cgColor : nil
        appearance = solid ? NSAppearance(named: color.isDark ? .darkAqua : .aqua) : nil
        layoutTabs()
    }

    // MARK: Content

    func update(_ g: TabGroup) {
        group = g
        guard draggingTab == nil else { return }      // don't rebuild under a tab being dragged
        // Rebuild only when the tabs themselves change. Everything else (running, closed window,
        // opening, badge) updates the tabs in place, so a hover or click in progress isn't lost.
        let split = g.split.map { $0.left + "+" + $0.right } ?? ""
        let key = Prefs.style.rawValue + "|" + (g.title ?? "") + "|" + g.members.joined(separator: ",") + "|" + split
            + "|" + g.placement.rawValue
        if key != layoutKey {
            placement = g.placement
            layoutKey = key
            rebuild(g)
            return
        }
        for t in tabViews { if let bid = t.bid { t.apply(Self.state(of: bid, in: g)) } }
        if g.activeBid != activeBid || g.isSplitShowing != pairLive {
            pairLive = g.isSplitShowing
            setActive(g.activeBid, animated: true)
        }
    }

    private static func state(of bid: String, in g: TabGroup) -> TabView.State {
        let running = Apps.running(bid) != nil
        let windowless = running && g.windowless.contains(bid)
        let name = Apps.name(bid)
        let opening = g.opening == bid
        let tip = opening ? "Opening \(name)…"
            : !running ? "\(name) isn't open. Click to open it."
            : windowless ? "\(name) has no open window. Click to reopen it." : nil
        let subtitle = g.placement.isSide && running && !windowless ? g.titles[bid] : nil
        return TabView.State(title: name, subtitle: subtitle, dimmed: !running || windowless, opening: opening, badge: DockBadges.current[bid],
                             tooltip: tip, canQuit: running, canCloseWindow: running && !windowless)
    }

    private func rebuild(_ g: TabGroup) {
        tabViews.forEach { $0.removeFromSuperview() }
        nameView?.removeFromSuperview()
        plusView?.removeFromSuperview()
        tabViews = []
        nameView = nil
        pair = g.split.map { [$0.left, $0.right] } ?? []

        if let title = g.title {
            let n = TabView(kind: .name, vertical: vertical, state: .init(title: title, tooltip: "Click to rename this group"))
            n.onClick = { [weak g] in if let g { Huddle.shared.rename(g) } }
            n.menuProvider = { [weak g] in g.map { Huddle.shared.tabMenu($0, $0.active) } ?? NSMenu() }
            container.addSubview(n)
            nameView = n
        }
        for bid in g.members {
            let t = TabView(kind: .app, bid: bid, icon: Apps.icon(bid), vertical: vertical, state: Self.state(of: bid, in: g))
            t.onClick = { [weak g] in
                guard let g, let i = g.members.firstIndex(of: bid) else { return }
                Huddle.shared.switchTo(g, i, activate: true)
            }
            t.onOptionClick = { [weak g] in if let g { Huddle.shared.optionClick(bid, in: g) } }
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
        let plus = vertical
            ? TabView(kind: .add, icon: Self.plusSymbol, vertical: true, state: .init(title: "Add App", tooltip: "Add an app to this group"))
            : TabView(kind: .add, state: .init(title: "+", tooltip: "Add an app to this group"))
        plus.onClick = { [weak g, weak plus] in
            guard let g, let plus, let window = plus.window else { return }
            // Pop up at a screen point rather than in the bar's window: a menu tied to the bar's window
            // raises the bar above the app window while it opens (a flicker under the tabs).
            let p = window.convertPoint(toScreen: plus.convert(NSPoint(x: 0, y: plus.vertical ? -2 : 0), to: nil))
            Huddle.shared.addMenu(g).popUp(positioning: nil, at: p, in: nil)
        }
        container.addSubview(plus)
        plusView = plus
        pairLive = g.isSplitShowing
        layoutTabs()
        setActive(g.activeBid, animated: false)
    }

    private func setActive(_ bid: String?, animated: Bool) {
        activeBid = bid
        let pairShowing = pairLive
        for t in tabViews {
            t.active = t.bid == bid
            t.shown = pairShowing && t.bid != bid && t.bid.map(pair.contains) == true
        }
        placeHighlight(animated: animated)
    }

    /// The frame spanning a split's two tabs (they're always next to each other).
    private func pairRect() -> NSRect? {
        let idx = tabViews.indices.filter { tabViews[$0].bid.map(pair.contains) == true }
        guard idx.count == 2 else { return nil }
        return slotFrame(idx[0]).union(slotFrame(idx[1]))
    }

    /// Sidebar rows keep their spacing, but the highlight (and the hover fill) sits a little inside the row.
    static let rowFillInset = NSSize(width: 2, height: 3)
    private func fill(_ r: NSRect) -> NSRect {
        vertical ? r.insetBy(dx: Self.rowFillInset.width, dy: Self.rowFillInset.height) : r
    }

    /// The active-tab highlight is one view that glides between tabs. When the active tab is a side of
    /// the split, it stretches over both of the split's tabs, so they read as one joined capsule.
    private func placeHighlight(animated: Bool) {
        let joined = pairRect()
        let pairShowing = pairLive
        if let joined, !pairShowing {
            pairOutline.frame = fill(joined)
            pairOutline.radius = tabRadius
            pairOutline.isHidden = false
        } else {
            pairOutline.isHidden = true
        }
        guard let i = tabViews.firstIndex(where: { $0.bid == activeBid }) else { highlight.isHidden = true; return }
        let target = fill(pairShowing ? (joined ?? slotFrame(i)) : slotFrame(i))
        let wasHidden = highlight.isHidden || highlight.frame.isEmpty
        highlight.isHidden = false
        highlight.radius = tabRadius
        if animated && !wasHidden && Prefs.animateTabs {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                ctx.allowsImplicitAnimation = true
                highlight.animator().frame = target
            }
        } else {
            highlight.frame = target
        }
    }

    private static let plusSymbol = NSImage(systemSymbolName: "plus", accessibilityDescription: "Add App")?
        .withSymbolConfiguration(.init(pointSize: 11, weight: .medium))

    private func slotFrame(_ i: Int) -> NSRect {
        if vertical {
            return NSRect(x: rowX, y: tabsTop - CGFloat(i + 1) * rowH - CGFloat(i) * gap, width: rowW, height: rowH)
        }
        let h = barHeight - 6
        return NSRect(x: tabsStartX + CGFloat(i) * (tabW + gap), y: container.bounds.height - barHeight + 3, width: tabW, height: h)
    }

    private func layoutTabs() {
        container.frame = background.bounds
        if !vertical { sizeButtons.forEach { $0.isHidden = true } }
        if vertical { layoutVertical() } else { layoutHorizontal() }
        if draggingTab == nil { placeHighlight(animated: false) }
        if let o = dropOverlay { o.frame = dropRect(); layoutDropLabel(o) }
    }

    /// While the window's edge next to the sidebar is dragged: re-lays out the rows for `w` without
    /// moving the panel (its glass already reaches on behind the window).
    func setLiveWidth(_ w: CGFloat) {
        collapseNow()
        guard placement.isSide, abs(w - sideWidth) >= 0.5 else { return }
        sideWidth = w
        if !overlayMode {
            // The outer edge stays put; the panel and its glass follow the new width.
            var r = frame
            let pw = w + windowCorner
            if placement == .left { r.size.width = pw } else { r.origin.x = r.maxX - pw; r.size.width = pw }
            setFrame(r, display: true)
            glassShown = dockedGlass(width: w, height: r.height)
            glassHidden = glassShown
            background.frame = glassShown
            updateCornerMask()
        }
        layoutTabs()
    }

    /// A docked sidebar's glass: square on the window's side (it runs on past the panel's edge there, which
    /// clips it), rounded on the outside.
    private func dockedGlass(width w: CGFloat, height h: CGFloat) -> NSRect {
        NSRect(x: placement == .left ? 0 : -14, y: 0, width: w + windowCorner + 14, height: h)
    }

    /// Trims the panel to the tabs plus, where they meet the window, the slivers outside the window's two
    /// rounded corners there, so the glass fills those corners instead of showing what's behind. None while
    /// the bar floats over the window or is expanded on hover.
    private func updateCornerMask() {
        root.wantsLayer = true
        let b = root.bounds
        let r = windowCorner
        guard !overlayMode, !expanding, b.width > r, b.height > r else { root.layer?.mask = nil; return }
        let p = CGMutablePath()
        // A sliver: the square corner, along both edges for r, and the window's arc between them.
        func notch(corner c: CGPoint, center o: CGPoint, from a0: CGFloat, to a1: CGFloat) {
            p.move(to: c)
            p.addArc(center: o, radius: r, startAngle: a0, endAngle: a1, clockwise: false)
            p.closeSubpath()
        }
        let hp = CGFloat.pi / 2
        if placement == .top {
            p.addRect(CGRect(x: 0, y: r, width: b.width, height: b.height - r))
            notch(corner: CGPoint(x: 0, y: r), center: CGPoint(x: r, y: 0), from: hp, to: 2 * hp)
            notch(corner: CGPoint(x: b.width, y: r), center: CGPoint(x: b.width - r, y: 0), from: 0, to: hp)
        } else if placement == .left {
            let e = b.width - r                       // the window's left edge
            p.addRect(CGRect(x: 0, y: 0, width: e, height: b.height))
            notch(corner: CGPoint(x: e, y: b.height), center: CGPoint(x: e + r, y: b.height - r), from: hp, to: 2 * hp)
            notch(corner: CGPoint(x: e, y: 0), center: CGPoint(x: e + r, y: r), from: 2 * hp, to: 3 * hp)
        } else {
            p.addRect(CGRect(x: r, y: 0, width: b.width - r, height: b.height))   // the window's right edge is at x = r
            notch(corner: CGPoint(x: r, y: b.height), center: CGPoint(x: 0, y: b.height - r), from: 0, to: hp)
            notch(corner: CGPoint(x: r, y: 0), center: CGPoint(x: 0, y: r), from: 3 * hp, to: 4 * hp)
        }
        let m = (root.layer?.mask as? CAShapeLayer) ?? CAShapeLayer()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        m.frame = b
        m.path = p
        CATransaction.commit()
        root.layer?.mask = m
    }

    /// The part of the panel the sidebar shows in: `sideWidth` wide, at the panel's outer edge. The rest
    /// of the panel is behind the window.
    private func sideArea() -> NSRect {
        let b = container.bounds
        let w = min(shownWidth, b.width)
        return NSRect(x: placement == .right ? b.width - w : 0, y: 0, width: w, height: b.height)
    }

    /// Sidebar: the group's name (if it has one), then a row per tab, then "Add App".
    private func layoutVertical() {
        let a = sideArea()
        let compact = Prefs.style == .compact
        let iconOnly = a.width < sidebarMinNamed
        // Rows stop 8 pt short of the window's edge, so its resize zone can't take their clicks.
        let toWindow: CGFloat = 8, toOuter: CGFloat = 6
        rowX = a.minX + (placement == .left ? toOuter : toWindow)
        rowW = max(20, a.width - toOuter - toWindow)
        // Expanded on hover, the rows keep the icons-only strip's spots and sizes and just grow sideways:
        // no group name pushing them down, icons where they were.
        let strip = expanding ? sidebarIconsOnly - toOuter - toWindow : 0
        var y = a.maxY - 8
        if let nameView {
            nameView.isHidden = iconOnly || expanding
            if !iconOnly && !expanding {
                let h: CGFloat = compact ? 24 : 28
                nameView.frame = NSRect(x: rowX, y: y - h, width: rowW, height: h)
                y -= h + 4
            }
        }
        let n = CGFloat(tabViews.count)
        // "Add App" is as tall as an app row, so its hover fill is the same squarish shape.
        var addH: CGFloat = compact ? 32 : 40
        var h: CGFloat = compact ? 32 : 40
        // The width buttons at the bottom: stacked in the icons-only strip (and kept that tall while it's
        // expanded, so the rows don't move), side by side otherwise.
        let bs: CGFloat = compact ? 24 : 28, bGap: CGFloat = 2
        let stacked = iconOnly || expanding
        let nb = CGFloat(sizeButtons.count)
        let footer = (stacked ? nb * bs + (nb - 1) * bGap : bs) + 8
        // Lots of tabs: rows get shorter rather than running off the bottom (no scrolling for now).
        let avail = y - 8 - addH - gap - footer
        if n > 0, n * (h + gap) > avail { h = max(compact ? 24 : 30, floor(avail / n - gap)) }
        rowH = h
        addH = h
        // Icons only: each row (and the highlight) keeps the size it has in the icons-only strip, at the
        // outer edge, instead of stretching into a wide rectangle while the sidebar is dragged wider or
        // narrower.
        if iconOnly {
            let w = min(rowW, sidebarIconsOnly - toOuter - toWindow)
            if placement == .right { rowX += rowW - w }
            rowW = w
        }
        tabsTop = y
        for (i, t) in tabViews.enumerated() {
            t.iconOnly = iconOnly
            t.iconStrip = strip
            t.showsSubtitle = a.width >= sidebarMinTitles
            if t !== draggingTab { t.frame = slotFrame(i) }
        }
        plusView?.iconOnly = iconOnly
        plusView?.iconStrip = strip
        let plusY = y - n * (h + gap) - addH
        plusView?.frame = NSRect(x: rowX, y: plusY, width: rowW, height: addH)
        // Expanded on hover: the group's name goes under the last row, below a thin line, so the rows above
        // stay where they are in the strip.
        let nameBelow = expanding && !iconOnly && nameView != nil
        nameDivider.isHidden = !nameBelow
        if nameBelow, let nameView {
            let nh: CGFloat = compact ? 24 : 28
            nameDivider.frame = NSRect(x: rowX + 6, y: plusY - 7, width: max(0, rowW - 12), height: 1)
            nameView.isHidden = false
            nameView.frame = NSRect(x: rowX, y: plusY - 12 - nh, width: rowW, height: nh)
        }
        if let nameField {
            if let nameView, !nameView.isHidden { placeNameField(nameField, over: nameView) } else { endRename(save: true) }
        }
        let current = sideWidth < sidebarMinTitles ? 0 : 1
        let vertical = iconOnly
        let k = CGFloat(sizeButtons.count)
        let rowLeft = vertical ? rowX + (rowW - bs) / 2 : rowX + (rowW - k * bs - (k - 1) * bGap) / 2
        for (i, b) in sizeButtons.enumerated() {
            b.isHidden = false
            b.selected = i == current
            b.frame = vertical
                ? NSRect(x: rowLeft, y: a.minY + 8 + (k - 1 - CGFloat(i)) * (bs + bGap), width: bs, height: bs)
                : NSRect(x: rowLeft + CGFloat(i) * (bs + bGap), y: a.minY + 8, width: bs, height: bs)
        }
    }

    private func layoutHorizontal() {
        let h = barHeight - 6
        let y = container.bounds.height - barHeight + 3
        let pad: CGFloat = 5, plusW = barHeight - 8
        let n = CGFloat(max(1, tabViews.count))
        func width(nameW: CGFloat) -> CGFloat {
            let start = pad + (nameView == nil ? 0 : nameW + 8)
            return min(160, (container.bounds.width - start - plusW - pad - gap * n) / n)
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
    }

    // MARK: Dragging tabs (reorder, or drag off the bar to remove)

    private var draggingTab: TabView?
    private var dragOffsetX: CGFloat = 0
    private var dragOffsetY: CGFloat = 0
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
        dragOffsetY = q.y - t.frame.minY
        pairOutline.isHidden = true      // the tabs come apart while dragging; placed again after
        t.removeFromSuperview()
        container.addSubview(t)          // draw above the other tabs
    }

    private func dragMoved(_ t: TabView, _ p: NSPoint) {
        let q = container.convert(p, from: nil)
        var target: Int
        if vertical {
            // Up and down to reorder; more than 40 pt sideways out of the sidebar (over the window) to remove.
            let a = sideArea()
            dragOff = q.x < a.minX - 40 || q.x > a.maxX + 40
            let last = tabViews.count - 1
            let minY = slotFrame(last).minY, maxY = slotFrame(0).minY
            t.frame.origin.y = min(max(q.y - dragOffsetY, minY), maxY)
            target = Int(((tabsTop - t.frame.maxY) / (rowH + gap)).rounded())
        } else {
            let stripMid = container.bounds.height - barHeight / 2
            dragOff = abs(q.y - stripMid) > barHeight * 1.4
            let maxX = tabsStartX + CGFloat(tabViews.count - 1) * (tabW + gap)
            t.frame.origin.x = min(max(q.x - dragOffsetX, tabsStartX), maxX)
            target = Int(((t.frame.minX - tabsStartX) / (tabW + gap)).rounded())
        }
        t.alphaValue = dragOff ? 0.35 : 1
        target = dragOff ? dragFrom : max(0, min(tabViews.count - 1, target))
        if target != dragTo {
            dragTo = target
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.15
                ctx.allowsImplicitAnimation = true
                var slot = 0
                for o in tabViews where o !== t {
                    if slot == dragTo { slot += 1 }
                    o.animator().frame = slotFrame(slot)
                    if o.bid == activeBid { highlight.animator().frame = fill(slotFrame(slot)) }
                    slot += 1
                }
            }
        }
        if t.bid == activeBid { highlight.frame = fill(t.frame) }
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
            }
            placeHighlight(animated: true)
        }
    }

    // MARK: Drop target (dragging another app's window onto this bar)

    private func dropRect() -> NSRect {
        if vertical { return sideArea().insetBy(dx: 4, dy: 4) }
        return NSRect(x: 3, y: container.bounds.height - barHeight + 2, width: container.bounds.width - 6, height: barHeight - 4)
    }

    /// Where a window dragged over this bar offers to join the group (screen coordinates): the tab strip,
    /// or the whole sidebar.
    func dropZone() -> NSRect {
        let f = frame
        if vertical {
            let w = min(sideWidth, f.width)
            return NSRect(x: placement == .right ? f.maxX - w : f.minX, y: f.minY, width: w, height: f.height)
        }
        return NSRect(x: f.minX, y: f.maxY - barHeight - 10, width: f.width, height: barHeight + 20)
    }

    /// The drop overlay's label: one line on the top bar; "Add" over the app's name in a sidebar, or
    /// just a + with icons only.
    private func layoutDropLabel(_ o: FillView) {
        guard let l = o.subviews.first as? NSTextField else { return }
        let lh = l.intrinsicContentSize.height
        l.frame = NSRect(x: 4, y: (o.bounds.height - lh) / 2, width: max(0, o.bounds.width - 8), height: lh)
    }

    func setDropTarget(_ appName: String?) {
        if let appName {
            collapseNow()
            if dropOverlay == nil {
                let o = FillView()
                o.color = NSColor.controlAccentColor.withAlphaComponent(0.22)
                o.borderColor = .controlAccentColor
                let l = NSTextField(wrappingLabelWithString: "")
                l.font = .systemFont(ofSize: 12, weight: .semibold)
                l.alignment = .center
                o.addSubview(l)
                container.addSubview(o)
                dropOverlay = o
            }
            guard let o = dropOverlay else { return }
            o.frame = dropRect()
            o.radius = tabRadius
            if let l = o.subviews.first as? NSTextField {
                l.stringValue = !vertical ? "Add \(appName) to this group"
                    : sideWidth < sidebarMinNamed ? "+" : "Add\n\(appName)"
                l.preferredMaxLayoutWidth = max(0, o.bounds.width - 8)
                layoutDropLabel(o)
            }
            alphaValue = 1
            orderFrontRegardless()
        } else if let o = dropOverlay {
            o.removeFromSuperview()
            dropOverlay = nil
            needsOrder = true
        }
    }

    // MARK: Positioning

    /// Positions the bar for `windowFrame` (AX coordinates). Normally the bar sits above the
    /// window and extends down behind it; in auto-hide mode (or with no room above) it floats
    /// as a pill over the window's top edge. Returns true in that floating "overlay" case.
    /// A sidebar sits beside the window, as tall as it, and its glass reaches on behind the window
    /// (see `sidebarReach`), so the window's rounded corners on that side show glass.
    @discardableResult
    func position(for windowFrame: CGRect, _ g: TabGroup) -> Bool {
        let widthChanged = sideWidth != g.sidebarWidth
        placement = g.placement
        sideWidth = g.sidebarWidth
        lastWindowFrame = windowFrame
        docked = placement.isSide && !g.autoHides
        if expanding && (!placement.isSide || sideWidth >= sidebarMinNamed) { collapseNow() }
        let sw = shownWidth
        let ax: CGRect                    // the panel, AX coordinates
        let overlay: Bool
        let radius: CGFloat
        var shown: NSRect, hidden: NSRect // the glass inside the panel (Cocoa coordinates, y up)
        if placement.isSide && !g.autoHides {
            // Exactly as wide as it shows, from its outer edge (wider over the window while expanded on hover).
            let outer = placement == .left ? windowFrame.minX - sideWidth : windowFrame.maxX + sideWidth
            // Plus the corner fill over the window's edge, except while expanded (it covers that anyway).
            let pw = expanding ? sw : sw + windowCorner
            ax = CGRect(x: placement == .left ? outer : outer - pw, y: windowFrame.minY, width: pw, height: windowFrame.height)
            overlay = false
            radius = 12
            shown = expanding ? NSRect(origin: .zero, size: ax.size) : dockedGlass(width: sw, height: ax.height)
            hidden = shown
        } else if placement.isSide {
            // Floating over the window's edge (Auto-Hide, or a split showing), flush with the window's top,
            // side and bottom: the same spot the docked sidebar takes (a pair's area starts where the docked
            // sidebar's outer edge was), so the rows don't shift when it switches. The panel reaches from
            // the window's edge to the card's far edge, so a slide comes out of the window's edge.
            let inset: CGFloat = 0
            let w = sw + inset
            ax = CGRect(x: placement == .left ? windowFrame.minX : windowFrame.maxX - w, y: windowFrame.minY + inset,
                        width: w, height: max(100, windowFrame.height - 2 * inset))
            overlay = true
            radius = 12
            shown = NSRect(x: placement == .left ? inset : 0, y: 0, width: sw, height: ax.height)
            // Parked 8 pt past the panel's edge: the glass draws a rim just outside its bounds, which
            // otherwise showed as a 1 px dark line on the window's edge.
            hidden = shown.offsetBy(dx: placement == .left ? -(w + 8) : w + 8, dy: 0)
        } else {
            let h = barHeight
            var top = windowFrame.minY - h
            if let visible = Screens.visibleAX(for: windowFrame) { top = max(top, visible.minY) }
            overlay = Prefs.autoHide || top > windowFrame.minY - h
            if overlay {
                // A pill over the window's top edge. The panel reaches up to the window's top edge, so a
                // slide comes down out of it.
                let inset: CGFloat = 4
                ax = CGRect(x: windowFrame.minX + 8, y: windowFrame.minY, width: max(120, windowFrame.width - 16), height: h + inset)
                shown = NSRect(x: 0, y: 0, width: ax.width, height: h)
                hidden = shown.offsetBy(dx: 0, dy: h + inset + 8)     // past the edge, rim included
            } else {
                // Plus the corner fill over the window's top edge. Square bottom corners where it meets the
                // window: the glass runs on past the panel's bottom edge, which clips it.
                ax = CGRect(x: windowFrame.minX, y: top, width: windowFrame.width, height: h + windowCorner)
                shown = NSRect(x: 0, y: -14, width: ax.width, height: ax.height + 14)
                hidden = shown
            }
            radius = overlay ? h / 2 : 12
        }
        if overlay != overlayMode || cornerRadius != radius {
            overlayMode = overlay
            setCornerRadius(radius)
        }
        // The icons-only strip (where hovering expands it): the sidebar's own width at its outer edge.
        hoverZone.frame = placement.isSide && sideWidth < sidebarMinNamed
            ? NSRect(x: placement == .left ? 0 : ax.width - sideWidth, y: 0, width: sideWidth, height: ax.height) : .zero
        let r = Screens.flip(ax)
        let resized = frame.size != r.size
        if resized { setFrame(r, display: true) } else if frame.origin != r.origin { setFrameOrigin(r.origin) }
        if shown != glassShown || hidden != glassHidden {
            glassShown = shown
            glassHidden = hidden
            background.frame = revealed || !slides ? shown : hidden
            layoutTabs()
            updateHint(animated: false)
        } else if resized || widthChanged {
            layoutTabs()
            updateHint(animated: false)
        }
        updateCornerMask()
        return overlay || expanding
    }

    // MARK: Hover to expand

    private var canExpand: Bool {
        guard placement.isSide, sideWidth < sidebarMinNamed, isVisible, revealed, alphaValue == 1, background.alphaValue == 1,
              !ignoresMouseEvents, draggingTab == nil, dropOverlay == nil, NSEvent.pressedMouseButtons == 0,
              lastWindowFrame != nil, let g = group, !g.dragging, !g.resizingSidebar else { return false }
        return true
    }

    private func pointer(in r: NSRect) -> Bool {
        convertToScreen(root.convert(r, to: nil)).contains(NSEvent.mouseLocation)
    }

    /// A click on the strip (picking a tab) starts the expand delay over, so clicking through tabs doesn't
    /// set off the expansion mid-pick. It expands 0.75 s after the last click if the pointer stays.
    override func sendEvent(_ event: NSEvent) {
        if !expanding, placement.isSide, [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type) {
            expandWork?.cancel()
            expandWork = nil
        }
        super.sendEvent(event)
        // The delay starts counting again once the button is up (a click's mouse-up; a tab drag's is taken
        // by its own loop, and the next pointer move restarts it instead).
        if !expanding, placement.isSide, [.leftMouseUp, .rightMouseUp, .otherMouseUp].contains(event.type) {
            DispatchQueue.main.async { [weak self] in self?.hoverBegan() }
        }
    }

    /// The pointer is on the icons-only strip: expand once it has rested there for 0.75 s.
    private func hoverBegan() {
        guard !expanding || expandTarget < sidebarExpanded else { return }
        if expanding { animate(to: sidebarExpanded); return }      // back over it while it collapses
        if expandWork?.isCancelled == true { expandWork = nil }
        guard expandWork == nil, canExpand else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.expandWork = nil
            guard self.canExpand, self.pointer(in: self.hoverZone.frame) else { return }
            self.expand()
        }
        expandWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75, execute: work)
    }

    private func expand() {
        guard !expanding, let f = lastWindowFrame, let g = group else { return }
        // Shrink a docked sidebar's glass to its strip first (the rest is behind the window anyway), then
        // stack the panel just above the window, so nothing shows over the window until the glass grows.
        // The flush makes the window server draw the narrow glass before the panel moves up.
        // It stays at the normal level: switching a glass panel's level (floating → normal) makes the glass
        // re-render a shade darker for about half a second (measured), which showed as a flash as it collapsed.
        expanding = true
        hoverW = sideWidth
        outsideSince = nil
        position(for: f, g)
        if docked, level == .normal, let wid = g.activeWID {
            CATransaction.flush()
            order(.above, relativeTo: Int(wid))
        }
        animate(to: sidebarExpanded)
    }

    private func animate(to w: CGFloat) {
        if w < sidebarExpanded { tabViews.forEach { $0.buttonsPinned = false } }   // collapsing: buttons go first
        animFrom = hoverW
        expandTarget = w
        animStart = CACurrentMediaTime()
        if expandLink == nil {
            let link = root.displayLink(target: self, selector: #selector(expandTick))
            link.add(to: .main, forMode: .common)
            expandLink = link
        }
    }

    @objc private func expandTick() {
        guard expanding, let f = lastWindowFrame, let g = group else { collapseNow(); return }
        if g.dragging || g.resizingSidebar || !isVisible || !revealed || dropOverlay != nil { collapseNow(); return }
        let now = CACurrentMediaTime()
        // Collapse once the pointer has been off the glass for 0.15 s, but not mid-click, mid-drag or
        // while one of its menus is open.
        let busy = NSEvent.pressedMouseButtons != 0 || draggingTab != nil || nameField != nil
            || RunLoop.current.currentMode == .eventTracking
        if pointer(in: background.frame.insetBy(dx: -2, dy: -2)) || busy {
            outsideSince = nil
        } else if expandTarget > sideWidth {
            if outsideSince == nil { outsideSince = now }
            if now - outsideSince! >= 0.15 { animate(to: sideWidth) }
        }
        let t = min(1, (now - animStart) / 0.18)
        let e = 1 - pow(1 - t, 3)                    // ease out
        let w = (animFrom + (expandTarget - animFrom) * e).rounded()
        if w != hoverW { hoverW = w; position(for: f, g) }
        if t >= 1 && expandTarget <= sideWidth { collapseNow(); return }
        if t >= 1 && animFrom != expandTarget {
            animFrom = expandTarget                  // done growing: once
            tabViews.forEach { $0.buttonsPinned = true }
        }
    }

    /// Back to the plain icons-only strip, at once: stacked behind the window again (a docked sidebar),
    /// then its glass reaches on behind the window as before.
    private func collapseNow() {
        expandWork?.cancel()
        expandWork = nil
        expandLink?.invalidate()
        expandLink = nil
        tabViews.forEach { $0.buttonsPinned = false }
        guard expanding else { return }
        expanding = false
        hoverW = 0
        // Back behind the window before the glass reaches behind it again (order first, glass after).
        if docked, isVisible, level == .normal, let wid = group?.activeWID { order(.below, relativeTo: Int(wid)) }
        needsOrder = true
        if let f = lastWindowFrame, let g = group { position(for: f, g) }
    }

    /// Slide applies to a bar floating over its window; a docked bar always fades.
    private var slides: Bool { Prefs.revealStyle == .slide && overlayMode }

    /// Auto-Hide: shows or hides the bar, by sliding its glass in from the window's edge or by fading.
    func setRevealed(_ on: Bool, animated: Bool) {
        revealed = on
        ignoresMouseEvents = !on
        updateHint(animated: animated)
        if slides {
            alphaValue = 1
            background.alphaValue = 1
            let target = on ? glassShown : glassHidden
            guard animated else { background.frame = target; return }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.2
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                ctx.allowsImplicitAnimation = true
                background.animator().frame = target
            }
        } else {
            // Fade the glass, not the panel, so the hint line (outside the glass) can stay.
            background.frame = glassShown
            alphaValue = 1
            guard animated else { background.alphaValue = on ? 1 : 0; return }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.15
                background.animator().alphaValue = on ? 1 : 0
            }
        }
    }

    /// The hint shows while a floating sidebar is hidden: 3 × 32 pt, 3 pt in from the window's edge, halfway
    /// down. When the sidebar comes out, the hint travels out with it to the sidebar's inner edge as it fades,
    /// and comes back the same way when the sidebar hides.
    private func updateHint(animated: Bool) {
        let on = placement.isSide && overlayMode && !revealed
        let b = root.bounds
        let h: CGFloat = 32
        let y = ((b.height - h) / 2).rounded()
        let rest = NSRect(x: placement == .right ? b.width - 6 : 3, y: y, width: 3, height: h)
        let out = NSRect(x: placement == .right ? glassShown.minX + 3 : glassShown.maxX - 6, y: y, width: 3, height: h)
        guard animated else {
            hint.frame = on ? rest : out
            hint.alphaValue = on ? 1 : 0
            return
        }
        if on && hint.alphaValue == 0 { hint.frame = out }     // come back in from where the sidebar's edge is
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = slides ? 0.2 : 0.15
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            ctx.allowsImplicitAnimation = true
            hint.animator().frame = on ? rest : out
            hint.animator().alphaValue = on ? 1 : 0
        }
    }
    // MARK: Renaming in place

    /// A sidebar showing the group's name: edit it right there. Return saves, Esc cancels, clicking
    /// anywhere else saves. Returns false when there's no name on screen to edit (use the dialog).
    func beginRename() -> Bool {
        guard vertical, nameField == nil, let nameView, !nameView.isHidden, isVisible, let g = group else { return false }
        let f = BarTextField(string: g.title ?? "")
        f.placeholderString = "Group name"
        f.font = .systemFont(ofSize: Prefs.style == .compact ? 11 : 12, weight: .bold)
        f.isBezeled = false
        f.isBordered = false
        f.drawsBackground = false
        f.focusRingType = .none
        nameBox.color = NSColor.labelColor.withAlphaComponent(0.08)
        nameBox.borderColor = NSColor.labelColor.withAlphaComponent(0.12)
        nameBox.borderWidth = 1
        nameBox.radius = 7
        container.addSubview(nameBox)
        f.cell?.isScrollable = true
        f.cell?.wraps = false
        f.cell?.usesSingleLineMode = true
        f.delegate = self
        container.addSubview(f)
        nameField = f
        nameView.alphaValue = 0
        placeNameField(f, over: nameView)
        makeKey()
        makeFirstResponder(f)
        f.currentEditor()?.selectAll(nil)
        NotificationCenter.default.addObserver(self, selector: #selector(renameLostKey), name: NSWindow.didResignKeyNotification, object: self)
        return true
    }

    private lazy var barFieldEditor: BarFieldEditor = {
        let e = BarFieldEditor()
        e.isFieldEditor = true
        return e
    }()
    override func fieldEditor(_ createFlag: Bool, for object: Any?) -> NSText? {
        object is BarTextField ? barFieldEditor : super.fieldEditor(createFlag, for: object)
    }

    private func placeNameField(_ f: NSTextField, over n: NSView) {
        // The box spans the name's row with 10 pt of room either side of the text and 6 pt above and below.
        let th = f.intrinsicContentSize.height
        let box = NSRect(x: n.frame.minX + 2, y: (n.frame.midY - (th + 12) / 2).rounded(), width: max(40, n.frame.width - 4), height: th + 12)
        nameBox.frame = box
        f.frame = NSRect(x: box.minX + 10, y: box.minY + 6, width: max(20, box.width - 20), height: th)
    }

    @objc private func renameLostKey() { endRename(save: true) }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if sel == #selector(NSResponder.insertNewline(_:)) { endRename(save: true); return true }
        if sel == #selector(NSResponder.cancelOperation(_:)) { endRename(save: false); return true }
        return false
    }

    private func endRename(save: Bool) {
        guard let f = nameField else { return }
        nameField = nil              // first: everything below can come back here
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: self)
        let text = f.stringValue
        f.delegate = nil
        f.removeFromSuperview()
        nameBox.removeFromSuperview()
        nameView?.alphaValue = 1
        guard let g = group else { return }
        if save { Huddle.shared.setTitle(g, text) }
        Huddle.shared.focusGroupApp(g)
    }

    /// Hidden while another window covers the group's window next to the tabs (see Huddle.updateOcclusion).
    /// While hidden it also lets every click through (a hidden panel still took the clicks meant for the
    /// tabs under it, e.g. the other group's at the same spot), and coming back it goes in front of other
    /// groups' bars.
    private(set) var occluded = false
    func setOccluded(_ on: Bool) {
        guard on != occluded else { return }
        occluded = on
        if on { collapseNow() }
        root.isHidden = on
        super.ignoresMouseEvents = on || wantsMouseIgnored
        if !on, isVisible { orderFrontRegardless() }
    }
    private var wantsMouseIgnored = false
    override var ignoresMouseEvents: Bool {
        get { super.ignoresMouseEvents }
        set { wantsMouseIgnored = newValue; super.ignoresMouseEvents = newValue || occluded }
    }

    func hide() {
        endRename(save: true)
        collapseNow()
        if isVisible { orderOut(nil) }
        needsOrder = true
    }
    func invalidate() { layoutKey = "" }
}

// MARK: - Split animations

/// Huddle can't animate other apps' windows (moving them frame by frame through Accessibility is jumpy,
/// and hiding is instant), so when a split starts, ends, comes back or swaps with another tab, it covers
/// the group's windows with cards (the app's icon on a window-coloured card) that slide and resize from
/// the old layout to the new one, while the real windows change underneath. Then the cards fade away.
/// A floating panel that's never re-levelled (see the glass level gotcha) and ignores the mouse.
final class SplitCurtain {
    static let shared = SplitCurtain()
    static let duration: TimeInterval = 0.4
    private let panel: NSPanel
    private var cards: [String: NSView] = [:]
    private var generation = 0
    private var animDone = false
    private var windowsReady = false
    private(set) var playing = false

    private init() {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle, .fullScreenAuxiliary]
        panel.contentView = NSView()
        panel.contentView?.wantsLayer = true
    }

    /// `before`/`after`: each app on screen and its window's frame (AX coordinates), before and after the
    /// change. Apps in both move and resize; leaving ones slide out toward their side and fade; arriving
    /// ones slide in from their side (or fade in, if they fill the frame).
    func play(before: [String: CGRect], after: [String: CGRect]) {
        stop()
        let all = Array(before.values) + Array(after.values)
        guard var union = all.first else { return }
        for r in all { union = union.union(r) }
        generation += 1
        playing = true
        animDone = false
        windowsReady = false
        let screen = Screens.flip(union)
        panel.setFrame(screen, display: false)
        panel.alphaValue = 1
        guard let root = panel.contentView else { return }
        root.subviews.forEach { $0.removeFromSuperview() }
        cards = [:]
        // AX → the panel's own coordinates (y up).
        func local(_ r: CGRect) -> NSRect {
            NSRect(x: r.minX - union.minX, y: union.maxY - r.maxY, width: r.width, height: r.height)
        }
        let mid = union.midX
        // Off to the side the window is on, by 40% of its width.
        func slid(_ r: CGRect) -> NSRect {
            let l = local(r)
            return l.offsetBy(dx: (r.midX < mid ? -1 : 1) * r.width * 0.4, dy: 0)
        }
        let fills = { (r: CGRect) in abs(r.width - union.width) < 2 }
        // A plain backdrop over the whole area for the whole animation, so the real windows (which change
        // right away underneath) only show once the cards have arrived and everything fades.
        let backdrop = NSView(frame: local(union))
        backdrop.wantsLayer = true
        NSApp.effectiveAppearance.performAsCurrentDrawingAppearance {
            backdrop.layer?.backgroundColor = NSColor.windowBackgroundColor.blended(withFraction: 0.18, of: .black)?.cgColor
        }
        backdrop.layer?.cornerRadius = 16
        root.addSubview(backdrop)
        var leaving: [(NSView, NSRect)] = [], moving: [(NSView, NSRect)] = [], arriving: [(NSView, NSRect)] = []
        // Leaving cards go underneath, arriving ones on top.
        for (bid, r) in before where after[bid] == nil {
            let c = Self.card(bid, frame: local(r))
            root.addSubview(c)
            leaving.append((c, fills(r) ? local(r) : slid(r)))
        }
        for (bid, r) in before where after[bid] != nil {
            let c = Self.card(bid, frame: local(r))
            root.addSubview(c)
            moving.append((c, local(after[bid]!)))
        }
        for (bid, r) in after where before[bid] == nil {
            let c = Self.card(bid, frame: fills(r) ? local(r).insetBy(dx: r.width * 0.02, dy: r.height * 0.02) : slid(r))
            c.alphaValue = 0
            root.addSubview(c)
            arriving.append((c, local(r)))
        }
        panel.orderFrontRegardless()
        // Draw the cover now, before the caller unhides any app: otherwise the apps can show for a frame
        // before the cards do.
        panel.display()
        CATransaction.flush()
        let gen = generation
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = Self.duration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            ctx.allowsImplicitAnimation = true
            for (c, to) in leaving { c.animator().frame = to; c.animator().alphaValue = 0 }
            for (c, to) in moving { c.animator().frame = to }
            for (c, to) in arriving { c.animator().frame = to; c.animator().alphaValue = 1 }
        }, completionHandler: { [weak self] in
            guard let self, self.generation == gen else { return }
            self.animDone = true
            self.finishIfReady(gen)
        })
        // If the windows never report ready, uncover them anyway.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self, self.generation == gen else { return }
            self.windowsReady = true
            self.finishIfReady(gen)
        }
    }

    /// The real windows are in place (the old tab is hidden): fade the cards once they've arrived.
    func windowsInPlace() {
        guard playing else { return }
        let gen = generation
        // A moment for the apps to draw at their new size.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, self.generation == gen else { return }
            self.windowsReady = true
            self.finishIfReady(gen)
        }
    }

    private func finishIfReady(_ gen: Int) {
        guard playing, generation == gen, animDone, windowsReady else { return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.12
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self, self.generation == gen else { return }
            self.stop()
        })
    }

    func stop() {
        generation += 1
        playing = false
        panel.orderOut(nil)
        panel.contentView?.subviews.forEach { $0.removeFromSuperview() }
        cards = [:]
    }

    private static func card(_ bid: String, frame: NSRect) -> NSView {
        let v = NSView(frame: frame)
        v.wantsLayer = true
        guard let l = v.layer else { return v }
        var bg = NSColor.windowBackgroundColor.cgColor, border = NSColor.separatorColor.cgColor
        NSApp.effectiveAppearance.performAsCurrentDrawingAppearance {
            bg = NSColor.windowBackgroundColor.cgColor
            border = NSColor.separatorColor.cgColor
        }
        l.backgroundColor = bg
        l.cornerRadius = 16
        l.borderWidth = 1
        l.borderColor = border
        l.masksToBounds = true
        let icon = NSImageView(image: Apps.icon(bid) ?? NSImage())
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = true
        icon.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin, .maxYMargin]
        icon.frame = NSRect(x: (frame.width - 72) / 2, y: (frame.height - 72) / 2, width: 72, height: 72)
        v.addSubview(icon)
        return v
    }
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
    var watches: [String: WindowWatch] = [:]   // per on-screen member: its window's move/resize/close notifications
    var reconcileWork: DispatchWorkItem?       // a pending re-fit of the split's two windows (see Huddle.reconcile)
    var activeWID: CGWindowID?
    var shownWIDs: [CGWindowID] = []   // the windows on screen: the active one, plus the split's other side
    var dragging = false           // bar is hidden while the window is dragged/resized
    var dragStart: [CGRect]?       // the on-screen windows' frames when the mouse went down
    var dragMouseX: CGFloat = 0    // the pointer's x when the mouse went down (screen x is the same in AX and AppKit)
    var revealed = false           // auto-hide: bar currently shown
    var lastHover = Date.distantPast
    var revealUntil = Date.distantPast
    var liveUntil = Date.distantPast   // position the bar from the live (window server) frame until then
    var opening: String?           // app being opened for this group; shown once its window exists
    var split: Split?              // two tabs shown side by side (at most one pair per group)
    var openFocus: String?         // the tab to focus once `opening` has a window (for a split, maybe the other side)
    var placement: TabPlacement = .top
    var sidebarWidth: CGFloat = 200
    /// The window's edge next to the sidebar is being dragged: the sidebar follows it live (see trackDrags).
    var resizingSidebar = false
    /// Single tab → split in a sidebar group: the sidebar stays docked next to the old window until both
    /// sides of the pair are in place (cleared in hideOthers), so its spot never shows the desktop.
    var holdDock = false
    /// Sidebar rows' second line: each tab's window title, cleaned up (see Huddle.cleanTitle).
    var titles: [String: String] = [:]
    let bar = TabBar()

    init(id: UUID = UUID(), members: [String], active: Int = 0, frame: CGRect? = nil) {
        self.id = id
        self.members = members
        self.active = active
        self.frame = frame
    }
    var activeBid: String? { members.indices.contains(active) ? members[active] : nil }
    var name: String { title ?? members.map(Apps.name).joined(separator: " + ") }

    /// A member that can be on screen: open, with a window, and not still opening.
    func available(_ bid: String) -> Bool { opening != bid && !windowless.contains(bid) && Apps.running(bid) != nil }
    /// Both sides of the split can show. While one side's window is closed (or its app quit), the split
    /// waits: the other side shows alone at full size, and reopening the closed side brings the pair back.
    var splitUsable: Bool { split.map { available($0.left) && available($0.right) } ?? false }
    /// The focused tab is a side of the split, and both sides are on screen.
    var isSplitShowing: Bool { split?.contains(activeBid) == true && splitUsable }
    var pairShown = false          // whether the windows were last laid out as a pair (see refresh)
    var onScreen: [String: CGRect] = [:]   // the windows refresh last saw on screen (AX frames), for SplitCurtain
    /// The members on screen: both sides of a showing split, or just the active tab.
    var shownMembers: [String] {
        if isSplitShowing, let s = split { return [s.left, s.right] }
        return activeBid.map { [$0] } ?? []
    }
    func partner(of bid: String) -> String? { split?.partner(of: bid) }

    /// The sidebar sits next to the window. Otherwise it's hidden: while a split shows in a sidebar
    /// group, the pair takes the sidebar's space too. (Auto-Hide for sidebars comes later; until then a
    /// sidebar stays docked.)
    var docked: Bool { placement.isSide && !isSplitShowing && !Prefs.autoHide }
    /// The bar floats over the window and shows only while the pointer is at the window's edge: Auto-Hide,
    /// or a sidebar group showing a split (the pair takes the sidebar's space).
    var autoHides: Bool { Prefs.autoHide || (placement.isSide && isSplitShowing && !holdDock) }
    /// The space kept clear next to the window(s) on screen.
    var room: Room {
        switch placement {
        case .top: return Room(top: reservedSpace)
        case .left: return Room(left: docked ? sidebarWidth : 0)
        case .right: return Room(right: docked ? sidebarWidth : 0)
        }
    }
    /// The group's whole footprint: the window plus a docked sidebar beside it.
    func outer(of f: CGRect) -> CGRect {
        switch placement {
        case .top: return f
        case .left: return CGRect(x: f.minX - sidebarWidth, y: f.minY, width: f.width + sidebarWidth, height: f.height)
        case .right: return CGRect(x: f.minX, y: f.minY, width: f.width + sidebarWidth, height: f.height)
        }
    }
    /// The window frame that goes with a footprint (the inverse of `outer`).
    func inner(of o: CGRect) -> CGRect {
        switch placement {
        case .top: return o
        case .left: return CGRect(x: o.minX + sidebarWidth, y: o.minY, width: o.width - sidebarWidth, height: o.height)
        case .right: return CGRect(x: o.minX, y: o.minY, width: o.width - sidebarWidth, height: o.height)
        }
    }
    /// Whether the group frame leaves the sidebar's space out (a sidebar group without Auto-Hide). Then a
    /// split's pair also covers that space.
    var frameExcludesSidebar: Bool { placement.isSide && !Prefs.autoHide }
    /// Where a split's two windows go: the group frame, plus the sidebar's space in a sidebar group.
    var pairArea: CGRect? { frame.map { frameExcludesSidebar ? outer(of: $0) : $0 } }
    /// The group frame that goes with a pair's area (the inverse of `pairArea`).
    func frame(forPairArea a: CGRect) -> CGRect { frameExcludesSidebar ? inner(of: a) : a }
    /// The group's footprint on screen: its frame plus the top bar's strip or a docked sidebar.
    func footprint(of f: CGRect) -> CGRect {
        if placement == .top { return CGRect(x: f.minX, y: f.minY - reservedSpace, width: f.width, height: f.height + reservedSpace) }
        return frameExcludesSidebar ? outer(of: f) : f
    }
    /// The group frame that goes with a footprint (the inverse of `footprint`).
    func frame(inFootprint o: CGRect) -> CGRect {
        if placement == .top { return CGRect(x: o.minX, y: o.minY + reservedSpace, width: o.width, height: o.height - reservedSpace) }
        return frameExcludesSidebar ? inner(of: o) : o
    }

    /// Where a member's window goes: the whole group frame, or its half of the pair's area for a side
    /// of the split.
    func slot(_ bid: String) -> CGRect? {
        guard let f = frame else { return nil }
        guard let s = split, s.contains(bid), splitUsable, let f = pairArea else { return f }
        let leftW = (f.width * s.ratio).rounded()
        return bid == s.left
            ? CGRect(x: f.minX, y: f.minY, width: leftW, height: f.height)
            : CGRect(x: f.minX + leftW, y: f.minY, width: f.width - leftW, height: f.height)
    }

    /// Drops the split if a side left the group, and keeps the two tabs next to each other, left first.
    func validateSplit() {
        guard let s = split else { return }
        guard s.left != s.right, members.contains(s.left), let ri = members.firstIndex(of: s.right) else { split = nil; return }
        guard members.firstIndex(of: s.left)! + 1 != ri else { return }
        let focused = activeBid
        members.remove(at: ri)
        members.insert(s.right, at: members.firstIndex(of: s.left)! + 1)
        if let focused, let i = members.firstIndex(of: focused) { active = i }
    }

    func stopObserving() {
        watches.values.forEach { $0.stop() }
        watches = [:]
    }
}

/// Notifications for one on-screen window of a group: the active tab's, or a side of the split. Each
/// side has its own, so a notification always says which app's window it was about.
final class WindowWatch {
    weak var group: TabGroup?
    let bid: String
    let window: AXUIElement
    private(set) var observer: AXObserver?

    init?(_ g: TabGroup, bid: String, window: AXUIElement, pid: pid_t) {
        group = g
        self.bid = bid
        self.window = window
        var obs: AXObserver?
        let created = AXObserverCreate(pid, { _, _, note, refcon in
            guard let refcon else { return }
            let watch = Unmanaged<WindowWatch>.fromOpaque(refcon).takeUnretainedValue()
            guard let g = watch.group, g.watches[watch.bid] === watch else { return }
            switch note as String {
            case kAXUIElementDestroyedNotification: Huddle.shared.windowGone(g, watch, minimized: false)
            case kAXWindowMiniaturizedNotification: Huddle.shared.windowGone(g, watch, minimized: true)
            case kAXTitleChangedNotification: Huddle.shared.updateTitles(g, [watch.bid])
            default: Huddle.shared.windowChanged(g, watch.bid)
            }
        }, &obs)
        guard created == .success, let obs else { return nil }
        observer = obs
        let ref = Unmanaged.passUnretained(self).toOpaque()
        for n in [kAXMovedNotification, kAXResizedNotification, kAXUIElementDestroyedNotification,
                  kAXWindowMiniaturizedNotification, kAXTitleChangedNotification] {
            AXObserverAddNotification(obs, window, n as CFString, ref)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
    }

    func stop() {
        if let o = observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(o), .commonModes) }
        observer = nil
    }
}

/// Two tabs of a group shown side by side. They act as one tab: clicking either shows both.
struct Split: Equatable {
    var left: String
    var right: String
    var ratio: CGFloat             // the left side's share of the group's width
    func contains(_ bid: String?) -> Bool { bid == left || bid == right }
    func partner(of bid: String) -> String? { bid == left ? right : bid == right ? left : nil }
}

struct SavedGroup: Codable {
    var title: String?
    var id: UUID
    var members: [String]
    var active: Int
    var frame: CGRect?
    // Optional, so groups saved before split view still load (and older builds ignore these).
    var split: [String]?           // [left, right]
    var ratio: Double?
    var placement: String?         // nil = top
    var sidebarWidth: Double?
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
    private var lastFront: String?          // the app that was frontmost before the latest activation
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
        nc.addObserver(self, selector: #selector(appHidden(_:)), name: NSWorkspace.didHideApplicationNotification, object: nil)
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
        let want = Prefs.autoHide || displayLink == nil || groups.contains { $0.autoHides }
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
        if trusted { updateAutoHide() }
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
        updateFastTimer()          // on while any bar auto-hides (also a split showing in a sidebar group)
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
        updateOcclusion()
        if tick % 5 == 0 { syncHiddenFrames() }
        // Sidebar rows show each tab's window title. The one on screen tells us when it changes; hidden
        // apps' titles change too (the Spotify web app's follows the track), so those are re-read.
        if tick % 10 == 0 { for g in groups where g.placement.isSide { updateTitles(g, g.members) } }
        if tick % 20 == 0 { save() }
    }

    @objc func refreshAll() {
        guard trusted else { return }
        let order = Screens.windowOrder()
        for g in groups { refresh(g, order: order) }
        updateOcclusion()
    }

    /// The tabs sit above every app window now, so a group whose window is behind another window (e.g.
    /// another group's, at the same spot) would show its tabs over that window. A group's tabs hide while
    /// the window edge next to them is covered by any window that isn't the group's own.
    private func updateOcclusion() {
        let stack = Screens.windowStack()
        for g in groups {
            let own = Set(g.shownWIDs)
            guard g.bar.isVisible, let idx = stack.firstIndex(where: { own.contains($0.id) }) else { g.bar.setOccluded(false); continue }
            let area = g.onScreen.values.reduce(CGRect.null) { $0.union($1) }
            guard !area.isNull else { g.bar.setOccluded(false); continue }
            let band: CGRect
            switch g.placement {
            case .top: band = CGRect(x: area.minX, y: area.minY, width: area.width, height: 12)
            case .left: band = CGRect(x: area.minX, y: area.minY, width: 12, height: area.height)
            case .right: band = CGRect(x: area.maxX - 12, y: area.minY, width: 12, height: area.height)
            }
            // Any of the group's own apps' windows don't count (mid-switch the new tab's window is on top
            // before refresh knows it's the one showing).
            let mine = Set(g.members.compactMap { Apps.running($0)?.processIdentifier })
            let covered = stack[..<idx].contains { w in
                guard !own.contains(w.id), !mine.contains(w.pid) else { return false }
                let i = w.frame.intersection(band)
                return !i.isNull && i.width * i.height > band.width * band.height * 0.3
            }
            g.bar.setOccluded(covered)
        }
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

    /// Subscribes to the group's on-screen windows (the active tab's, plus the other side of a showing
    /// split): moved or resized (keep the bar on them), and closed or minimized (react now instead of on
    /// the next refresh). Windows that left the screen are dropped.
    private func watch(_ g: TabGroup, _ wins: [String: (AXUIElement, pid_t)]) {
        for (bid, old) in g.watches where wins[bid].map({ !CFEqual($0.0, old.window) }) ?? true {
            old.stop()
            g.watches[bid] = nil
        }
        for (bid, (w, pid)) in wins where g.watches[bid] == nil {
            g.watches[bid] = WindowWatch(g, bid: bid, window: w, pid: pid)
        }
    }

    /// An on-screen window was just closed (e.g. ⌘W or its red button) or minimized. If the app has no
    /// window left, switch to the nearest tab right away, like closing a browser tab. The refresh loop
    /// would get there too, but only after a visible gap.
    func windowGone(_ g: TabGroup, _ watch: WindowWatch, minimized: Bool) {
        let bid = watch.bid                 // whose window it was, as of the notification
        // Let the app finish closing the window before asking it what's left.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [self] in
            guard groups.contains(where: { $0 === g }), g.watches[bid] === watch, g.shownMembers.contains(bid),
                  let app = Apps.running(bid), !app.isHidden else { return }
            watch.stop()
            g.watches[bid] = nil
            if let w = g.windows[bid], !AX.isUsable(w) { g.windows[bid] = nil }
            // Mid-switch, or just launched (splash screens come and go): the normal refresh handles it.
            guard Date() > suppressUntil, Date() > g.placingUntil, !isLaunching(app) else { refreshAll(); return }
            let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            let wasFront = front.map { $0 == bid || g.shownMembers.contains($0) } ?? false
            // Minimizing a side of the split ends the split, and the other side fills the frame.
            if minimized, g.isSplitShowing, AX.mainWindow(pid: app.processIdentifier) == nil,
               let p = g.partner(of: bid), let pi = g.members.firstIndex(of: p) {
                g.split = nil
                g.syncedFrame = nil
                save()
                switchTo(g, pi, activate: wasFront)
                return
            }
            // The app has another window (or the one minimized): the normal refresh handles it.
            guard !AX.hasAnyWindow(pid: app.processIdentifier) else { refreshAll(); return }
            g.windowlessSince = nil
            g.windowless.insert(bid)
            // A side of the split: the other side shows alone at full size until this one reopens. If it was
            // the side you weren't focused on, the tab you're on stays, now at full size.
            let next = bid == g.activeBid ? nextAfterClosing(g, g.active) : g.active
            if let next { switchTo(g, next, activate: wasFront) } else { refreshAll() }
        }
    }

    /// Called the instant an on-screen window moves or resizes.
    func windowChanged(_ g: TabGroup, _ bid: String) {
        guard groups.contains(where: { $0 === g }), Date() > suppressUntil,
              g.shownMembers.contains(bid), let w = g.watches[bid]?.window, var f = AX.frame(w) else { return }
        // The sidebar is following the window's edge (trackDrags); nothing moves until mouse-up.
        if g.resizingSidebar { return }
        // Don't let the window's top edge go into the tab bar's space. A sidebar's space is left alone
        // while the mouse is down: a window dragged into it squeezes the sidebar on mouse-up instead
        // (see sidebarDragEnded).
        var room = g.room
        if g.placement.isSide, NSEvent.pressedMouseButtons != 0 { room.left = 0; room.right = 0 }
        let clamped = Screens.clampBelowBar(f, previous: g.slot(bid), room: room)
        if clamped != f {
            AX.setFrame(w, clamped)
            f = AX.frame(w) ?? clamped
        }
        if g.isSplitShowing {
            // While the mouse is down the other side stays put (the bar is hidden meanwhile; see
            // trackDrags, which fits the pair together on mouse-up). Otherwise it's keyboard tiling or an
            // app moving itself: fit the pair together once it settles.
            if NSEvent.pressedMouseButtons == 0 { scheduleReconcile(g) }
            return
        }
        guard bid == g.activeBid else { return }
        // A docked sidebar while the mouse is down: this may be the first moment of dragging the window's
        // edge, before trackDrags has recognised it. Following the window here pushed the sidebar off the
        // screen's edge until mouse-up. trackDrags and mouse-up (sidebarDragEnded) handle it instead.
        if sidebarHeld(g) { return }
        g.frame = f
        if g.bar.isVisible {
            let live = clamped == f && Date() < g.liveUntil ? g.activeWID.flatMap(Screens.liveBounds) : nil
            g.bar.position(for: live ?? f, g)
        }
    }

    /// Re-fits the split after one side moved or was resized, once things are quiet for 0.12 s. Our own
    /// frame changes send notifications too; they end up here and find nothing to do.
    private func scheduleReconcile(_ g: TabGroup) {
        g.reconcileWork?.cancel()
        let work = DispatchWorkItem { [weak g] in if let g { Huddle.shared.reconcile(g) } }
        g.reconcileWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    /// Fits the split's two windows back together after one of them (P) moved or was resized:
    /// - P moved: the whole group frame moves with it, and the other side follows.
    /// - P was resized: the group's top and height come from P, its outer edge sets the group's edge on
    ///   that side, and its inner edge is the new divider. The other side fills the rest.
    /// Neither side gets narrower than its app allows. When both sides are in their slots, nothing happens.
    private func reconcile(_ g: TabGroup) {
        g.reconcileWork?.cancel()
        g.reconcileWork = nil
        guard groups.contains(where: { $0 === g }), g.isSplitShowing, let s = g.split, let old = g.pairArea,
              NSEvent.pressedMouseButtons == 0, Date() > suppressUntil else { return }
        var wins: [String: AXUIElement] = [:], frames: [String: CGRect] = [:]
        for b in [s.left, s.right] {
            // Full screen (green button) or minimized: leave it alone until it's back.
            guard let a = Apps.running(b), !a.isHidden, let w = window(g, b, pid: a.processIdentifier),
                  let f = AX.frame(w), !AX.bool(w, "AXFullScreen") else { return }
            wins[b] = w
            frames[b] = f
        }
        func near(_ a: CGRect, _ b: CGRect) -> Bool {
            abs(a.minX - b.minX) < 1 && abs(a.minY - b.minY) < 1 && abs(a.maxX - b.maxX) < 1 && abs(a.maxY - b.maxY) < 1
        }
        let changed = [s.left, s.right].filter { b in g.slot(b).map { !near(frames[b]!, $0) } ?? false }
        guard !changed.isEmpty else { return }
        // Usually one side changed. If both did, go by the one you're focused on.
        let p = changed.count == 1 ? changed[0] : (g.activeBid.flatMap { changed.contains($0) ? $0 : nil } ?? changed[0])
        guard let pf = frames[p], let ps = g.slot(p) else { return }
        var f = old
        if abs(pf.width - ps.width) < 1 && abs(pf.height - ps.height) < 1 {
            f = old.offsetBy(dx: pf.minX - ps.minX, dy: pf.minY - ps.minY)
            f = Screens.clampBelowBar(f, previous: nil, room: g.room)
        } else {
            let divider: CGFloat
            if p == s.left {
                f = CGRect(x: pf.minX, y: pf.minY, width: old.maxX - pf.minX, height: pf.height)
                divider = pf.maxX
            } else {
                f = CGRect(x: old.minX, y: pf.minY, width: pf.maxX - old.minX, height: pf.height)
                divider = pf.minX
            }
            // An edge dragged past the other side's far edge: keep the old frame and put both back.
            if f.width >= 400 {
                g.split?.ratio = (divider - f.minX) / f.width
            } else {
                f = old
            }
            f = Screens.clampBelowBar(f, previous: old, room: g.room)
        }
        g.frame = g.frame(forPairArea: f)
        // Narrower than the two apps allow together: the dragged edge stops where they still fit (the
        // other outer edge stays put), instead of the split ending.
        widenForPair(g, keepRight: p == s.left)
        if let n = g.split { g.split?.ratio = clampedRatio(g, n) }
        layoutPair(g, wins)
        save()
        refresh(g, order: Screens.windowOrder())
    }

    /// Puts both sides of the showing split in their slots. A side that won't get as narrow as its slot
    /// moves the divider (or ends the split if the two can't fit, and the focused side fills the frame).
    private func layoutPair(_ g: TabGroup, _ wins: [String: AXUIElement]) {
        guard !wins.allSatisfy({ setSlot(g, $0.key, $0.value) }) else { return }
        splitRefused(g)
        if g.isSplitShowing {
            for (b, w) in wins { setSlot(g, b, w) }
        } else {
            switchTo(g, g.active, activate: false)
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
            for g in groups where front.map(g.shownMembers.contains) == true {
                // Each window on its own: dragging the edge between a split's two windows changes one of
                // them but not the area they cover together.
                let live = g.shownWIDs.compactMap(Screens.liveBounds)
                guard live.count == g.shownWIDs.count, !live.isEmpty else { continue }
                if g.dragStart == nil { g.dragStart = live; g.dragMouseX = NSEvent.mouseLocation.x; continue }
                // Dragging the window's edge next to a docked sidebar resizes the sidebar: it stays on
                // screen and its rows follow the edge. (The panel doesn't move, so nothing has to stay
                // glued to the window.)
                if !g.dragging, g.docked, live.count == 1, let s0 = g.dragStart?.first, let l = live.first,
                   isSidebarEdgeDrag(g, from: s0, to: l) {
                    g.resizingSidebar = true
                    // Follow the pointer, not the window's reported frame: that only updates as fast as the
                    // app redraws while it's resized (fast for Messages, slow for Discord or Slack). The
                    // edge sits where it was grabbed, relative to the pointer. If the app lags behind or
                    // stops at its minimum width, the rows only reach under the window, onto glass.
                    let left = g.placement == .left
                    let edge = (left ? s0.minX : s0.maxX) + NSEvent.mouseLocation.x - g.dragMouseX
                    let outer = left ? s0.minX - g.sidebarWidth : s0.maxX + g.sidebarWidth
                    g.bar.setLiveWidth(min(sidebarReach, max(0, left ? edge - outer : outer - edge)))
                    continue
                }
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
                let start = g.dragStart?.first
                g.dragStart = nil
                guard g.dragging || g.resizingSidebar else { continue }
                if g.isSplitShowing {
                    // One side moved or was resized: fit the other side to it first (AX can lag behind
                    // the mouse for a moment), then fade the bar back in over the pair.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [self] in
                        guard g.dragging, NSEvent.pressedMouseButtons == 0 else { return }   // a new drag began
                        g.dragging = false
                        reconcile(g)
                        refreshAll()
                        showAfterDrag(g)
                    }
                    continue
                }
                let wasHidden = g.dragging
                g.dragging = false
                g.resizingSidebar = false
                // A sidebar group: the new width (a resize, or a window moved into the sidebar's space).
                // That sets the window's frame itself, so AX is up to date and live bounds aren't needed.
                if g.placement.isSide, g.docked, let start, sidebarDragEnded(g, from: start) {
                    g.liveUntil = .distantPast
                } else {
                    g.liveUntil = Date().addingTimeInterval(0.5)     // AX can lag behind for a moment
                    if let live = Self.liveUnion(g.shownWIDs) { g.bar.position(for: live, g) }
                }
                if let b = g.activeBid { windowChanged(g, b) }   // apply the "stay below the tabs" rule to the final frame
                refreshAll()
                if wasHidden { showAfterDrag(g) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.syncHiddenFrames() }
        }
    }

    /// A docked sidebar stays where it is while the mouse is down on its group (the window's edge may be
    /// dragged; see trackDrags). It's placed again on mouse-up.
    private func sidebarHeld(_ g: TabGroup) -> Bool {
        g.resizingSidebar || (g.docked && g.dragStart != nil && NSEvent.pressedMouseButtons != 0)
    }

    /// Only the window's edge next to the sidebar moved (its other edges stayed put).
    private func isSidebarEdgeDrag(_ g: TabGroup, from s: CGRect, to l: CGRect) -> Bool {
        let left = g.placement == .left
        let edgeMoved = left ? abs(l.minX - s.minX) > 0.5 : abs(l.maxX - s.maxX) > 0.5
        let otherEdge = left ? abs(l.maxX - s.maxX) : abs(l.minX - s.minX)
        return edgeMoved && otherEdge < 1 && abs(l.minY - s.minY) < 1 && abs(l.maxY - s.maxY) < 1
    }

    /// Mouse-up after the window of a docked sidebar group was dragged (`s` = its frame at mouse-down):
    /// - its edge next to the sidebar was dragged: the sidebar's outer edge stays put and its width is
    ///   the gap left over;
    /// - it was moved toward the sidebar's screen edge: the sidebar squeezes into the room that's left.
    /// Below 110 pt the sidebar snaps to icons only (52 pt); past 360 pt it snaps back to 360. The window's
    /// edge moves to match. Returns true if it set the window's frame.
    private func sidebarDragEnded(_ g: TabGroup, from s: CGRect) -> Bool {
        guard let bid = g.activeBid, let a = Apps.running(bid), !a.isHidden,
              let w = window(g, bid, pid: a.processIdentifier), let cur = AX.frame(w),
              let v = Screens.visibleAX(for: cur) else { return false }
        let left = g.placement == .left
        let oldW = g.sidebarWidth
        var e = cur
        let resized = abs(e.width - s.width) > 0.5 && (left ? abs(e.maxX - s.maxX) < 1 : abs(e.minX - s.minX) < 1)
        var newW: CGFloat
        if resized {
            let outer = left ? s.minX - oldW : s.maxX + oldW
            newW = Self.snapWidth(max(0, left ? e.minX - outer : outer - e.maxX))
            if left {
                let x = outer + newW
                e = CGRect(x: x, y: e.minY, width: e.maxX - x, height: e.height)
            } else {
                e.size.width = outer - newW - e.minX
            }
        } else {
            // Moved (or resized from another edge): the sidebar keeps its width if it still fits.
            let room = left ? e.minX - v.minX : v.maxX - e.maxX
            newW = room >= oldW ? oldW : room >= sidebarMinTitles ? sidebarMinTitles : sidebarIconsOnly
        }
        g.sidebarWidth = newW
        e = Screens.clampBelowBar(e, previous: s, room: g.room)      // e.g. squeezed past the icons-only strip
        let changed = abs(e.minX - cur.minX) > 0.5 || abs(e.width - cur.width) > 0.5 || abs(e.minY - cur.minY) > 0.5
        if changed { AX.setFrame(w, e) }
        g.frame = AX.frame(w) ?? e
        if newW != oldW { g.syncedFrame = nil; save() }
        g.bar.position(for: g.frame!, g)
        return changed || newW != oldW
    }

    private func updateDropTarget(for bid: String) {
        let mouse = NSEvent.mouseLocation
        var hit: TabGroup?
        for g in groups where !g.members.contains(bid) && g.bar.isVisible && g.bar.isOnActiveSpace {
            if g.autoHides { g.revealUntil = Date().addingTimeInterval(0.4) }   // show hidden bars as targets
            if g.bar.dropZone().contains(mouse) { hit = g; break }
        }
        guard hit !== dropGroup else { return }
        dropGroup?.bar.setDropTarget(nil)
        hit?.bar.setDropTarget(Apps.name(bid))
        dropGroup = hit
    }

    /// The bar comes back after a drag: fades in, unless it's an auto-hiding bar that's hidden anyway.
    private func showAfterDrag(_ g: TabGroup) {
        if g.autoHides && !g.revealed { g.bar.setRevealed(false, animated: false); return }
        fade(g, to: 1)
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
        for g in groups where g.bar.isVisible && g.autoHides {
            guard let wf = Self.liveUnion(g.shownWIDs) else { continue }
            let win = Screens.flip(wf)
            // The window's top edge for a top bar, its sidebar-side edge (full height) for a sidebar.
            let edge: NSRect
            switch g.placement {
            case .top: edge = NSRect(x: win.minX, y: win.maxY - 8, width: win.width, height: 12)
            case .left: edge = NSRect(x: win.minX - 4, y: win.minY, width: 12, height: win.height)
            case .right: edge = NSRect(x: win.maxX - 8, y: win.minY, width: 12, height: win.height)
            }
            let overBar = g.revealed && g.bar.frame.insetBy(dx: -8, dy: -8).contains(mouse)
            if edge.contains(mouse) || overBar || now < g.revealUntil { g.lastHover = now }
            let want = !g.dragging && now.timeIntervalSince(g.lastHover) < 0.6
            if want != g.revealed {
                g.revealed = want
                g.bar.setRevealed(want, animated: true)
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
        // A side of the split closed or reopened some other way (e.g. from the Dock): lay the windows out
        // again, as a pair or with the side you're on at full size.
        if settled, g.split?.contains(bid) == true, g.available(bid), g.pairShown != g.isSplitShowing, NSEvent.pressedMouseButtons == 0 {
            switchTo(g, g.active, activate: false)
            return
        }
        guard let w = window(g, bid, pid: app.processIdentifier), var f = AX.frame(w),
              let wid = AX.windowID(w), !AX.bool(w, "AXFullScreen"), let space = Spaces.of(Int(wid))
        else {
            g.bar.hide()
            handleMissingWindow(g, app)
            return
        }
        g.windowlessSince = nil
        if g.windowless.remove(bid) != nil { g.bar.update(g) }
        g.activeWID = wid
        let pair = g.isSplitShowing
        if settled {
            // Fallback for apps that don't send move/resize notifications: fix it up after the
            // mouse is released (at most once a second).
            let fixed = Screens.clampBelowBar(f, previous: g.slot(bid), room: g.room)
            if fixed != f, NSEvent.pressedMouseButtons == 0, Date().timeIntervalSince(g.lastFrameFix) > 1 {
                g.lastFrameFix = Date()
                AX.setFrame(w, fixed)
                f = AX.frame(w) ?? f
            }
            // A side of a split covers only part of the group frame, so it doesn't define it.
            if !pair, f != g.frame { g.frame = f }
        }
        // The other side of a showing split: the bar spans both windows.
        var area = f
        var wids = [wid]
        var watched = [bid: (w, app.processIdentifier)]
        var onScreen = [bid: f]
        if pair, let p = g.partner(of: bid), let pa = Apps.running(p), !pa.isHidden,
           let pw = window(g, p, pid: pa.processIdentifier), let pf = AX.frame(pw), let pwid = AX.windowID(pw) {
            // The other side went full screen (onto its own Space): no bar until it's back in its slot.
            if AX.bool(pw, "AXFullScreen") { g.bar.hide(); return }
            area = f.union(pf)
            wids.append(pwid)
            watched[p] = (pw, pa.processIdentifier)
            onScreen[p] = pf
            // Fallback for apps that don't send move/resize notifications: if a side isn't in its slot
            // once the mouse is up, fit the pair together (at most once a second).
            if settled, NSEvent.pressedMouseButtons == 0, !g.dragging, Date().timeIntervalSince(g.lastFrameFix) > 1,
               f != g.slot(bid) || pf != g.slot(p) {
                g.lastFrameFix = Date()
                scheduleReconcile(g)
            }
        }
        watch(g, watched)
        g.onScreen = onScreen
        if g.placement.isSide { updateTitles(g, watched.keys.filter { g.titles[$0] == nil }) }
        g.shownWIDs = wids
        let bar = g.bar
        // Position from the Accessibility frame. The window server's live frame is only used just
        // after a drag, when AX can lag. During a Space switch the live frame includes the slide
        // offset, which macOS also applies to the bar (it's on the same Space), so following it made
        // the bar trail behind the window and pop in at the end.
        let live = Date() < g.liveUntil ? Self.liveUnion(wids) : nil
        if sidebarHeld(g) { return }           // the sidebar may be following the window's edge (trackDrags)
        // About to float over the window (a split just showed in a sidebar group): hide it first, then move
        // it and stack it above, so it never shows on top of the windows by surprise.
        if g.autoHides, !g.revealed, bar.revealed { bar.setRevealed(false, animated: false) }
        // While the sidebar waits for a pair to finish showing, it stays next to the old window's frame.
        let overlay = bar.position(for: g.holdDock ? (g.frame ?? area) : (live ?? area), g)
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
        // With a split, below the lower of the two windows (else the strip would cover the top of the
        // other one), or in overlay mode above the upper one.
        if space == Spaces.active && bar.level == .normal {
            let barID = CGWindowID(bar.windowNumber)
            let idx = wids.compactMap { order.firstIndex(of: $0) }
            let wi = idx.count == wids.count ? (overlay ? idx.min() : idx.max()) : nil
            let bi = order.firstIndex(of: barID)
            let inPlace = wi != nil && bi != nil && bi! == wi! + (overlay ? -1 : 1)
            if bar.needsOrder || !inPlace {
                bar.order(overlay ? .above : .below, relativeTo: Int(wi.map { order[$0] } ?? wid))
                bar.needsOrder = false
            }
        }
        if g.autoHides {
            if justShown { bar.setRevealed(g.revealed, animated: false) }
            bar.ignoresMouseEvents = !g.revealed
        } else if !g.dragging && (!bar.revealed || (bar.alphaValue < 1 && !bar.isAnimatingIn)) {
            // Docked again (e.g. back from a split in a sidebar group): it's stacked behind the window by
            // now, so showing it can't flash over the window.
            bar.setRevealed(true, animated: false)
        }
    }

    /// The window server frame spanning all of `wids`.
    private static func liveUnion(_ wids: [CGWindowID]) -> CGRect? {
        let frames = wids.compactMap(Screens.liveBounds)
        guard let first = frames.first, frames.count == wids.count else { return nil }
        return frames.dropFirst().reduce(first) { $0.union($1) }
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
        if let next = nextAfterClosing(g, g.active) { switchTo(g, next, activate: app.isActive) } else { g.bar.update(g) }
    }

    /// Where to go when tab `i` closes: the other side of its split if it can show, else the nearest tab.
    private func nextAfterClosing(_ g: TabGroup, _ i: Int) -> Int? {
        if g.members.indices.contains(i), let p = g.partner(of: g.members[i]), let pi = g.members.firstIndex(of: p), g.available(p) { return pi }
        return nearestTab(g, to: i)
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
            let shown = g.shownMembers
            for bid in g.members where !shown.contains(bid) {
                // A side of the split goes to its half, everything else to the whole frame.
                guard let a = Apps.running(bid), a.isHidden, let w = hiddenWindow(g, bid, a) else { continue }
                if !setSlot(g, bid, w) { splitRefused(g); setSlot(g, bid, w) }
            }
            g.syncedFrame = f
        }
    }

    // MARK: Switching tabs

    func switchTo(_ g: TabGroup, _ index: Int, activate: Bool) {
        guard g.members.indices.contains(index) else { return }
        if g.opening != nil { g.opening = nil; g.openFocus = nil; g.bar.update(g) }   // a new switch cancels a pending open
        let bid = g.members[index]
        func ready(_ a: NSRunningApplication?) -> Bool { a.map { !isLaunching($0) && hasWindow($0) } ?? false }
        // The other side of the split that's showing is already on screen: only the focus moves.
        if index != g.active, g.isSplitShowing, let cur = g.activeBid, g.partner(of: cur) == bid,
           let app = Apps.running(bid), !app.isHidden, ready(app) {
            focusSide(g, index, app, activate: activate)
            return
        }
        if let app = Apps.running(bid), ready(app) {
            show(g, index, app, activate: activate)
        } else {
            open(g, index, activate: activate, focus: bid)
        }
    }

    /// Moves the focus to the other side of the showing split. Nothing hides or moves.
    private func focusSide(_ g: TabGroup, _ index: Int, _ app: NSRunningApplication, activate: Bool) {
        let bid = g.members[index]
        g.active = index
        suppressUntil = Date().addingTimeInterval(0.3)
        switchTarget = bid
        g.pairShown = g.isSplitShowing
        g.bar.update(g)
        if activate {
            app.activate()
            if let w = window(g, bid, pid: app.processIdentifier) { AX.focus(w, pid: app.processIdentifier) }
            keepBarAbove(g, app)
        }
        refreshAll()
        save()
    }

    /// A hidden member's window to resize: the one its tab last showed, else its biggest-looking one
    /// (never a small panel or dialog).
    private func hiddenWindow(_ g: TabGroup, _ bid: String, _ a: NSRunningApplication) -> AXUIElement? {
        if let w = g.windows[bid], AX.frame(w) != nil { return w }
        if let any = AX.anyWindow(pid: a.processIdentifier), let af = AX.frame(any), af.width >= 400, af.height >= 300 { return any }
        return nil
    }

    /// Shows a tab whose app is open with a window: unhide it (and the other side, for a split), put it
    /// in the frame, hide the others.
    private func show(_ g: TabGroup, _ index: Int, _ app: NSRunningApplication, activate: Bool) {
        let previous = g.active
        let wasDocked = g.placement.isSide && !g.autoHides
        // Work out the group's Space before anything changes (from the window it's showing now).
        let home = activate ? space(of: g) : nil
        g.active = index
        g.revealUntil = Date().addingTimeInterval(1.2)    // auto-hide: flash the bar so you see the switch
        let bid = g.members[index]
        suppressUntil = Date().addingTimeInterval(0.5)
        switchTarget = bid
        animateSplitChange(g)
        g.pairShown = g.isSplitShowing
        if wasDocked && g.isSplitShowing {
            g.holdDock = true
            // In case the pair never finishes showing.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if g.holdDock { g.holdDock = false; self.refreshAll() } }
        }
        g.bar.update(g)
        for b in g.shownMembers {
            guard let a = Apps.running(b) else { continue }
            if let home { bring(a, g, to: home) }
            if a.isHidden {
                // Into its slot while still hidden, so it appears at the right size.
                if let w = hiddenWindow(g, b, a), !setSlot(g, b, w) { splitRefused(g) }
                a.unhide()
            }
        }
        place(g, app, previous: previous, attempts: 15, activate: activate)
        save()
    }

    /// Covers a change to or from a split with the curtain's animation (see SplitCurtain). Only when a pair
    /// is involved (before or after), the group is on the Space you're looking at, and something moves.
    private func animateSplitChange(_ g: TabGroup) {
        // What was on screen. An app that just quit still counts: its card slides away.
        let before = g.onScreen.filter { Apps.running($0.key).map { !$0.isHidden } ?? true }
        var after: [String: CGRect] = [:]
        for b in g.shownMembers { if let r = g.slot(b) { after[b] = r } }
        guard before.count == 2 || after.count == 2, !before.isEmpty, !after.isEmpty,
              space(of: g) == Spaces.active, before != after else { return }
        SplitCurtain.shared.play(before: before, after: after)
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
    private func open(_ g: TabGroup, _ index: Int, activate: Bool, focus: String) {
        let bid = g.members[index]
        let app = Apps.running(bid)
        g.opening = bid
        g.openFocus = focus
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
            if let f = g.slot(bid), AX.frame(w) != f { AX.setFrame(w, f) }     // usually while it's still hidden
            // The tab that was clicked. For a split it can be the other side, which may need opening too.
            let focus = g.openFocus ?? bid
            g.openFocus = nil
            guard let fi = g.members.firstIndex(of: focus) else { return }
            if focus != bid {
                guard let fapp = Apps.running(focus), bigWindow(fapp) != nil else {
                    open(g, fi, activate: activate, focus: focus)
                    return
                }
                show(g, fi, fapp, activate: activate)
            } else {
                show(g, fi, app, activate: activate)
            }
            return
        }
        let waited = Date().timeIntervalSince(start)
        // Some apps don't make a window while hidden. If nothing shows up, ask again in the open.
        var retried = retried
        if !retried, waited > (app.map(isLaunching) == true ? 4 : 1.5) {
            retried = true
            request(bid, visibly: true)
        }
        guard waited < 20 else { g.opening = nil; g.openFocus = nil; g.bar.update(g); return }    // give up; the tab stays dim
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
        // Every app on screen for this tab: just this one, or both sides of a split.
        let shown = g.shownMembers
        var wins: [String: AXUIElement] = [:]
        for b in shown { if let a = Apps.running(b), let w = AX.mainWindow(pid: a.processIdentifier) { wins[b] = w } }
        if let w = wins[bid], wins.count == shown.count {
            for (b, bw) in wins { g.windows[b] = bw; g.windowless.remove(b) }
            if g.frame == nil, let f = AX.frame(w) { g.frame = Screens.roomForBar(f, g.room) }
            // Usually already in place. A side that won't get as narrow as its slot teaches us its minimum
            // width: move the divider (or end the split if the two can't fit) and place them again.
            if !wins.allSatisfy({ setSlot(g, $0.key, $0.value) }) {
                splitRefused(g)
                for (b, bw) in wins where g.shownMembers.contains(b) { setSlot(g, b, bw) }
            }
            // Activating an app only brings its own windows forward. Raise the other side too, so it
            // isn't left under some other app's window.
            let focusing = activate || app.isActive
            if focusing { for (b, bw) in wins where b != bid { AXUIElementPerformAction(bw, kAXRaiseAction as CFString) } }
            if activate { app.activate(); AX.focus(w, pid: pid); keepBarAbove(g, app) }
            // Hide the old tab only now that every side is in place, so the desktop never shows through.
            hideOthers(g, except: Set(g.shownMembers), focus: focusing ? app : nil)
        } else if attempts > 0 {
            g.placingUntil = Date().addingTimeInterval(0.6)
            if attempts == 15 {
                // Running but no window (e.g. you closed it): "reopen" it like clicking its Dock icon.
                for b in shown where wins[b] == nil {
                    guard let url = Apps.running(b)?.bundleURL else { continue }
                    let cfg = NSWorkspace.OpenConfiguration()
                    cfg.activates = activate && b == bid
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

    /// Activating an app raises its windows above everything at the normal level, including a bar that
    /// floats over them (Auto-Hide, a split's sidebar), which then showed under the new tab until the next
    /// refresh put it back on top. Put it back on top over the next few frames, as the raise lands.
    private func keepBarAbove(_ g: TabGroup, _ app: NSRunningApplication) {
        guard let bid = app.bundleIdentifier else { return }
        for delay in [0.0, 0.016, 0.033, 0.05, 0.075, 0.1, 0.15, 0.25] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                let bar = g.bar
                guard bar.floatsAbove, bar.isVisible, bar.level == .normal, g.activeBid == bid || g.shownMembers.contains(bid),
                      let w = g.windows[bid], let wid = AX.windowID(w) else { return }
                bar.order(.above, relativeTo: Int(wid))
            }
        }
    }

    private func hideOthers(_ g: TabGroup, except shown: Set<String>, focus app: NSRunningApplication?) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
            for other in g.members where !shown.contains(other) {
                self.whenCovered.removeValue(forKey: other)?()     // close its window / quit it, now that it's covered
                if let a = Apps.running(other), !a.isHidden { a.hide() }
            }
            g.holdDock = false          // the pair is in place: the sidebar can float over it now
            SplitCurtain.shared.windowsInPlace()
            if let app, !app.isActive {
                app.activate()
                AXUIElementSetAttributeValue(AXUIElementCreateApplication(app.processIdentifier),
                                             kAXFrontmostAttribute as CFString, kCFBooleanTrue)
                self.keepBarAbove(g, app)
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
        // A side of the split: it counts as closed from now on, so the split waits for it. If it's on
        // screen, the other side grows over it to full size first, and the action runs behind it.
        if let p = g.partner(of: bid) {
            let shownSide = g.isSplitShowing
            g.windowless.insert(bid)
            g.syncedFrame = nil
            if shownSide, let pi = g.members.firstIndex(of: p) {
                whenCovered[bid] = action
                switchTo(g, pi, activate: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.whenCovered.removeValue(forKey: bid)?() }
                return
            }
        }
        guard g.activeBid == bid, let i = g.members.firstIndex(of: bid), let next = nextAfterClosing(g, i) else {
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
            } else if i != g.active, g.isSplitShowing, let cur = g.activeBid, g.partner(of: cur) == bid {
                // You clicked the other side's window: only the focus moves, nothing hides.
                g.active = i
                g.bar.update(g)
                save()
            } else if i != g.active {
                // ⌘Tab / Dock click on another app in the group → switch to its tab (both sides, for a split).
                switchTo(g, i, activate: false)
            } else if !switching {
                // Active tab came forward (e.g. just launched or reopened): make sure it's in place.
                let shown = g.shownMembers
                let othersVisible = g.members.contains { !shown.contains($0) && Apps.running($0)?.isHidden == false }
                let w = AX.mainWindow(pid: app.processIdentifier)
                let slot = g.slot(bid)
                if othersVisible || w == nil || (slot != nil && w.flatMap(AX.frame) != slot) {
                    place(g, app, previous: i, attempts: 15, activate: false)
                } else if g.isSplitShowing, let p = g.partner(of: bid), lastFront.map(shown.contains) != true,
                          let pa = Apps.running(p), !pa.isHidden, let pw = window(g, p, pid: pa.processIdentifier) {
                    // Back from another app: activating this side only raised its own windows. Raise the
                    // other side too, so it isn't left under that app's windows.
                    AXUIElementPerformAction(pw, kAXRaiseAction as CFString)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                        if !app.isActive, g.activeBid == bid { app.activate() }
                    }
                }
            }
        }
        lastFront = bid
        updateHotKeys()
        refreshAll()
    }

    /// ⌘H on a side of the split that's showing hides the other side too: the pair hides as a unit.
    @objc private func appHidden(_ n: Notification) {
        if let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, let bid = app.bundleIdentifier {
            for g in groups where g.isSplitShowing && g.shownMembers.contains(bid) {
                if let p = g.partner(of: bid), let pa = Apps.running(p), !pa.isHidden { pa.hide() }
            }
        }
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
            if let f = g.slot(bid) { AX.setFrame(w, f) }
            // The other side of the split that's showing stays on screen, next to its partner.
            if Apps.running(g.activeBid) != nil, !g.shownMembers.contains(bid) { app.hide() }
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
            // A side quit: the split waits for it, and the other side fills the frame meanwhile.
            if let p = g.partner(of: bid) {
                g.syncedFrame = nil
                let wasOnScreen = g.activeBid == bid || (g.pairShown && g.activeBid == p)
                if wasOnScreen, let pi = g.members.firstIndex(of: p), g.available(p) {
                    switchTo(g, pi, activate: false)
                    continue
                }
            }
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
            g.validateSplit()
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
                g.frame = Screens.roomForBar(f, g.room)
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
        let oldSplit = g.split
        let wasShowing = g.isSplitShowing
        let bid = g.members.remove(at: from)
        g.members.insert(bid, at: to)
        if let s = g.split {
            if let p = s.partner(of: bid), let pi = g.members.firstIndex(of: p), let bi = g.members.firstIndex(of: bid) {
                // A side dropped on the other side of its partner swaps them; anywhere else ends the split.
                if abs(pi - bi) == 1 {
                    if (bi < pi) != (bid == s.left) { g.split = Split(left: s.right, right: s.left, ratio: 1 - s.ratio) }
                } else {
                    g.split = nil
                }
                g.syncedFrame = nil
            } else {
                g.validateSplit()        // a tab dropped between the two sides goes after the pair
            }
        }
        if let activeBid, let i = g.members.firstIndex(of: activeBid) { g.active = i }
        if g.split != oldSplit {
            splitChanged(g, reshow: wasShowing)
            return
        }
        refreshAll()
        save()
    }

    // MARK: Split view

    /// Why two apps can't sit side by side in the group's frame (their minimum widths add up to more
    /// than it), or nil if they fit.
    func splitProblem(_ g: TabGroup, _ a: String, _ b: String) -> String? {
        guard let width = g.pairArea?.width, MinWidths.of(a) + MinWidths.of(b) > width else { return nil }
        return "\(Apps.name(a)) and \(Apps.name(b)) don't fit side by side"
    }

    /// Widens the group's frame, within its screen, so both sides of the split fit at their minimum
    /// widths. `keepRight` keeps the right edge where it is (the left edge was dragged), else the left.
    private func widenForPair(_ g: TabGroup, keepRight: Bool) {
        guard let s = g.split, var f = g.pairArea, let v = Screens.visibleAX(for: f) else { return }
        let need = max(MinWidths.of(s.left), 200) + max(MinWidths.of(s.right), 200)
        guard f.width < need, need <= v.width else { return }
        if keepRight { f.origin.x = f.maxX - need }
        f.size.width = need
        if f.minX < v.minX { f.origin.x = v.minX }
        if f.maxX > v.maxX { f.origin.x = v.maxX - need }
        g.frame = g.frame(forPairArea: f)
    }

    /// Keeps the divider where neither side is narrower than its app allows.
    private func clampedRatio(_ g: TabGroup, _ s: Split) -> CGFloat {
        guard let w = g.pairArea?.width, w > 0 else { return s.ratio }
        // Apps whose minimum isn't known yet still keep 200 pt, so a drag can't squeeze a side to nothing.
        let lo = max(MinWidths.of(s.left), 200) / w, hi = 1 - max(MinWidths.of(s.right), 200) / w
        guard lo <= hi else { return 0.5 }
        return min(max(s.ratio, lo), hi)
    }

    /// Puts a member's window in its slot. For a side of the split, reads back the width the app
    /// accepted: if it's wider, that's the app's minimum width, which is saved. Returns false then.
    @discardableResult
    private func setSlot(_ g: TabGroup, _ bid: String, _ w: AXUIElement) -> Bool {
        guard let s = g.slot(bid) else { return true }
        if AX.frame(w) != s { AX.setFrame(w, s) }
        guard g.split?.contains(bid) == true, let got = AX.frame(w), got.width > s.width + 1 else { return true }
        MinWidths.set(bid, got.width)
        return false
    }

    /// A side turned out wider than its slot (its minimum width was just learned): move the divider so
    /// both fit, or end the split if they can't.
    private func splitRefused(_ g: TabGroup) {
        guard let s = g.split else { return }
        widenForPair(g, keepRight: false)
        if let why = splitProblem(g, s.left, s.right) {
            NSLog("Huddle: \(why); ending the split")
            g.split = nil
        } else {
            g.split?.ratio = clampedRatio(g, s)
        }
        g.syncedFrame = nil
        save()
    }

    /// Shows `other` next to `keep`. If `keep` is already a side of the split, `other` replaces its
    /// partner on the same side; otherwise `other` goes on the right. Any earlier split ends.
    func startSplit(_ g: TabGroup, keep: String, with other: String) {
        guard keep != other, g.members.contains(keep), g.members.contains(other) else { return }
        if let why = splitProblem(g, keep, other) { NSSound.beep(); NSLog("Huddle: \(why)"); return }
        let old = g.split
        let focused = g.activeBid
        g.members.removeAll { $0 == other }
        let k = g.members.firstIndex(of: keep)!
        var s: Split
        if let old, old.right == keep {
            g.members.insert(other, at: k)
            s = Split(left: other, right: keep, ratio: old.ratio)
        } else {
            g.members.insert(other, at: k + 1)
            s = Split(left: keep, right: other, ratio: old?.left == keep ? old!.ratio : 0.5)
        }
        s.ratio = clampedRatio(g, s)
        let wasShowing = g.isSplitShowing
        g.split = s
        if let focused, let i = g.members.firstIndex(of: focused) { g.active = i }
        splitChanged(g, reshow: wasShowing || g.isSplitShowing)
    }

    func swapSides(_ g: TabGroup) {
        guard let s = g.split, let li = g.members.firstIndex(of: s.left), let ri = g.members.firstIndex(of: s.right) else { return }
        let focused = g.activeBid
        g.members.swapAt(li, ri)
        var n = Split(left: s.right, right: s.left, ratio: 1 - s.ratio)   // each app keeps its width
        n.ratio = clampedRatio(g, n)
        g.split = n
        if let focused, let i = g.members.firstIndex(of: focused) { g.active = i }
        splitChanged(g, reshow: g.isSplitShowing)
    }

    func unsplit(_ g: TabGroup) {
        guard g.split != nil else { return }
        let wasShowing = g.isSplitShowing
        g.split = nil
        splitChanged(g, reshow: wasShowing)
    }

    /// After the split changed: if it's (or was) on screen, put the windows where they now belong.
    private func splitChanged(_ g: TabGroup, reshow: Bool) {
        g.syncedFrame = nil
        save()
        if reshow { switchTo(g, g.active, activate: true) } else { refreshAll() }
    }

    /// ⌥-click on a tab: show it next to the tab you're on. With a split showing, it replaces the side
    /// you're not focused on.
    func optionClick(_ bid: String, in g: TabGroup) {
        guard let front = g.activeBid, bid != front, let i = g.members.firstIndex(of: bid) else { return }
        if g.split?.contains(bid) == true { switchTo(g, i, activate: true); return }
        startSplit(g, keep: front, with: bid)
    }

    /// The split items for a tab's menu (also used by the menu bar's group menu).
    private func addSplitItems(_ m: NSMenu, _ g: TabGroup, for bid: String) {
        if let s = g.split, s.contains(bid) {
            m.addItem(ActionItem("Swap Sides") { [weak g] in if let g { Huddle.shared.swapSides(g) } })
            m.addItem(ActionItem("Unsplit \(Apps.name(s.left)) and \(Apps.name(s.right))") { [weak g] in
                if let g { Huddle.shared.unsplit(g) }
            })
        } else if let keep = g.activeBid, keep != bid {
            // Another tab: put it beside the one you're on.
            let title = "Split View with \(Apps.name(keep))"
            if let why = splitProblem(g, keep, bid) {
                m.addItem(disabledItem(title))
                m.addItem(disabledItem(why))
            } else {
                m.addItem(ActionItem(title) { [weak g] in if let g { Huddle.shared.startSplit(g, keep: keep, with: bid) } })
            }
        } else if g.members.count > 1 {
            // The tab you're on: pick what goes beside it.
            let sub = NSMenu()
            for other in g.members where other != bid {
                let item: NSMenuItem
                if splitProblem(g, bid, other) != nil {
                    item = disabledItem("\(Apps.name(other)) — doesn't fit beside \(Apps.name(bid))")
                    item.image = Apps.icon(other)
                } else {
                    item = ActionItem(Apps.name(other), image: Apps.icon(other)) { [weak g] in
                        if let g { Huddle.shared.startSplit(g, keep: bid, with: other) }
                    }
                }
                sub.addItem(item)
            }
            m.addItem(submenuItem("Split View with", sub))
        }
    }

    private func detach(_ bid: String) {
        if let g = group(containing: bid) { remove(bid, from: g) }
    }

    func remove(_ bid: String, from g: TabGroup) {
        guard let i = g.members.firstIndex(of: bid) else { return }
        let wasActive = i == g.active
        let wasShownSide = !wasActive && g.isSplitShowing && g.shownMembers.contains(bid)
        if g.split?.contains(bid) == true { g.split = nil; g.syncedFrame = nil }
        g.members.remove(at: i)
        g.windows[bid] = nil
        g.windowless.remove(bid)
        if let a = Apps.running(bid), a.isHidden { a.unhide() }
        if g.members.count < 2 { dissolve(g); return }
        if i < g.active { g.active -= 1 }
        g.active = min(g.active, g.members.count - 1)
        if wasActive || wasShownSide { switchTo(g, g.active, activate: true) }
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
    /// Saves a group's name (blank = no name: the bar lists the apps).
    func setTitle(_ g: TabGroup, _ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let new = t.isEmpty ? nil : t
        guard new != g.title else { return }
        g.title = new
        g.bar.invalidate()
        save()
        refreshAll()
    }

    /// Hands the keyboard back to the group's app (after renaming).
    func focusGroupApp(_ g: TabGroup) {
        guard let app = Apps.running(g.activeBid) else { return }
        app.activate()
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(app.processIdentifier),
                                     kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    }

    func rename(_ g: TabGroup) {
        // A sidebar showing the name edits it in place; otherwise (top bar, icons only) a dialog.
        if g.placement.isSide, g.bar.beginRename() { return }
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

    // MARK: Sidebar

    /// A window title as a sidebar row shows it: without the app's own name when that's tacked on with a
    /// separator ("general - CMUSV - Slack" → "general - CMUSV"), and nil when nothing else is left.
    static func cleanTitle(_ raw: String?, app: String) -> String? {
        func tidy(_ s: String) -> String {
            s.replacingOccurrences(of: "\u{200E}", with: "").replacingOccurrences(of: "\u{200F}", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard var t = raw.map(tidy), !t.isEmpty else { return nil }
        let name = tidy(app)
        for sep in [" - ", " — ", " – ", " | ", " · "] {
            if t.hasSuffix(sep + name) { t = String(t.dropLast(sep.count + name.count)) }
            if t.hasPrefix(name + sep) { t = String(t.dropFirst(sep.count + name.count)) }
        }
        t = tidy(t)
        return t.isEmpty || t.caseInsensitiveCompare(name) == .orderedSame ? nil : t
    }

    /// Re-reads the window titles of `bids` (only for a sidebar group) and updates the rows in place.
    func updateTitles(_ g: TabGroup, _ bids: [String]) {
        guard g.placement.isSide, groups.contains(where: { $0 === g }) else { return }
        var changed = false
        for bid in bids {
            var t: String?
            if let a = Apps.running(bid), !g.windowless.contains(bid) {
                // The tab's own window. Hidden apps report theirs as dialogs, so not only mainWindow.
                let w = a.isHidden ? hiddenWindow(g, bid, a) : (g.watches[bid]?.window ?? window(g, bid, pid: a.processIdentifier))
                t = Self.cleanTitle(w.flatMap { AX.string($0, kAXTitleAttribute) }, app: Apps.name(bid))
            }
            if g.titles[bid] != t { g.titles[bid] = t; changed = true }
        }
        if changed { g.bar.update(g) }
    }

    /// A sidebar width as saved: below the named minimum it snaps to the icons-only strip, and it never
    /// goes past the widest.
    static func snapWidth(_ w: CGFloat) -> CGFloat {
        // Two widths only (the owner's call): the icon strip, or the narrowest that shows window titles.
        // A drag lets go closer to one or the other.
        w < (sidebarIconsOnly + sidebarMinTitles) / 2 ? sidebarIconsOnly : sidebarMinTitles
    }

    /// Tabs on top, or a sidebar on the left or right. The group's footprint (window plus tabs) stays
    /// where it is: e.g. a full-width window under a top bar gets narrower by the sidebar's width and
    /// takes back the bar's height.
    func setPlacement(_ g: TabGroup, _ p: TabPlacement) {
        guard p != g.placement else { return }
        if let f = g.frame {
            // The footprint as it is now: the bar's strip above the window, or the sidebar beside it.
            let o = g.footprint(of: f)
            g.placement = p
            var n = g.frame(inFootprint: o)
            n = Screens.roomForBar(n, g.room)
            g.frame = n
            // Put the window(s) on screen in place now; hidden members follow via syncHiddenFrames.
            if g.isSplitShowing {
                layoutPair(g, g.watches.mapValues(\.window))
            } else if let bid = g.activeBid, let a = Apps.running(bid), !a.isHidden,
                      let w = window(g, bid, pid: a.processIdentifier) {
                AX.setFrame(w, n)
                g.frame = AX.frame(w) ?? n
            }
        } else {
            g.placement = p
        }
        g.syncedFrame = nil
        g.bar.invalidate()
        g.bar.needsOrder = true
        save()
        refreshAll()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.syncHiddenFrames() }
    }

    /// The sidebar's width buttons: the sidebar's outer edge stays put and the window gives or takes the
    /// difference (a docked sidebar), like dragging its edge. A floating sidebar just changes width.
    func setSidebarWidth(_ g: TabGroup, _ w: CGFloat) {
        guard g.placement.isSide, w != g.sidebarWidth else { return }
        if let f = g.frame {
            let o = g.footprint(of: f)
            g.sidebarWidth = w
            let n = Screens.roomForBar(g.frame(inFootprint: o), g.room)
            g.frame = n
            if g.isSplitShowing {
                layoutPair(g, g.watches.mapValues(\.window))
            } else if let bid = g.activeBid, let a = Apps.running(bid), !a.isHidden,
                      let win = window(g, bid, pid: a.processIdentifier) {
                AX.setFrame(win, n)
                g.frame = AX.frame(win) ?? n
            }
        } else {
            g.sidebarWidth = w
        }
        g.syncedFrame = nil
        g.bar.needsOrder = true
        save()
        refreshAll()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.syncHiddenFrames() }
    }

    // MARK: Tab bar settings

    /// `autoHideWas`: Auto-Hide's setting before this change, when it was just toggled.
    func applyBackground() { for g in groups { g.bar.applyBackground() } }

    /// Tab Background → Color…: switches to the solid color and opens the macOS Colors window (wheel,
    /// palettes, and a hex field under Color Sliders → RGB). The bars follow every change as you pick.
    func pickBackgroundColor() {
        Prefs.background = .color
        applyBackground()
        let p = NSColorPanel.shared
        p.setTarget(nil)
        p.setAction(nil)
        p.showsAlpha = true
        p.mode = .RGB
        p.color = NSColor(hex: Prefs.backgroundHex) ?? .black
        p.isContinuous = true
        p.setTarget(self)
        p.setAction(#selector(backgroundColorPicked(_:)))
        NSApp.activate()
        p.makeKeyAndOrderFront(nil)
    }

    @objc private func backgroundColorPicked(_ p: NSColorPanel) {
        Prefs.backgroundHex = p.color.hexString
        Prefs.background = .color
        applyBackground()
    }

    private func applyBarSettings(autoHideWas: Bool? = nil) {
        for g in groups {
            g.bar.invalidate()
            g.syncedFrame = nil
            g.revealed = false
            g.lastFrameFix = .distantPast
            // A sidebar group: with Auto-Hide on, the window takes the sidebar's space; off, it gives it back.
            // (A split's pair covers that space either way; only how the group frame is counted changes.)
            if let was = autoHideWas, was != Prefs.autoHide, g.placement.isSide, let f = g.frame {
                g.frame = Prefs.autoHide ? g.outer(of: f) : g.inner(of: f)
                if !g.isSplitShowing, let bid = g.activeBid, let a = Apps.running(bid), !a.isHidden,
                   let w = window(g, bid, pid: a.processIdentifier), let n = g.frame {
                    AX.setFrame(w, n)
                    g.frame = AX.frame(w) ?? n
                }
            }
            if g.isSplitShowing, let f = g.pairArea {
                // The pair moves down (or up) together, keeping the divider.
                let fixed = Screens.clampBelowBar(f, previous: nil, room: g.room)
                if fixed != f {
                    g.frame = g.frame(forPairArea: fixed)
                    layoutPair(g, g.watches.mapValues(\.window))
                }
            } else if let w = g.activeBid.flatMap({ g.watches[$0]?.window }), let f = AX.frame(w) {
                let fixed = Screens.clampBelowBar(f, previous: nil, room: g.room)
                if fixed != f { AX.setFrame(w, fixed); g.frame = AX.frame(w) ?? fixed }
            }
            g.bar.needsOrder = true
            g.bar.setRevealed(!g.autoHides, animated: false)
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
        func item(_ a: NSRunningApplication, _ b: String) -> NSMenuItem {
            ActionItem(a.localizedName ?? b, image: a.icon.map(Apps.small)) { [weak g] in
                if let g { Huddle.shared.add(b, to: g) }
            }
        }
        // Apps in no group first, then the ones in other groups, under a heading per group (adding one
        // moves it here).
        for a in apps { if let b = a.bundleIdentifier, group(containing: b) == nil { m.addItem(item(a, b)) } }
        for other in groups where other !== g {
            let inIt = apps.filter { $0.bundleIdentifier.map { other.members.contains($0) } ?? false }
            guard !inIt.isEmpty else { continue }
            if m.items.count > 0 { m.addItem(.separator()) }
            m.addItem(.sectionHeader(title: "Move from \(other.name)"))
            for a in inIt { m.addItem(item(a, a.bundleIdentifier!)) }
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
        addSplitItems(m, g, for: bid)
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

    /// A group in the menu bar menu: go to it (its current tab) or straight to one of its tabs. Nothing else;
    /// editing a group lives on its tabs' right-click menu.
    private func groupMenu(_ g: TabGroup) -> NSMenu {
        let m = NSMenu()
        m.addItem(ActionItem("Go to \(g.name)") { [weak g] in
            if let g { Huddle.shared.switchTo(g, g.active, activate: true) }
        })
        m.addItem(.separator())
        for (i, bid) in g.members.enumerated() {
            var title = Apps.name(bid)
            if let badge = DockBadges.current[bid] { title += badge.isEmpty ? "  •" : "  (\(badge))" }
            // ✓ the focused tab, – the other side of a split that's showing.
            let state: NSControl.StateValue = i == g.active ? .on : g.shownMembers.contains(bid) ? .mixed : .off
            m.addItem(ActionItem(title, image: Apps.icon(bid), state: state) { [weak g] in
                if let g { Huddle.shared.switchTo(g, i, activate: true) }
            })
        }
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
            if group(containing: frontBid) == nil, !groups.isEmpty {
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
        // Tab Bar (the owner's order and names): Tab Location, the tab-switch animation toggle, then
        // Vertical Tab Properties (Auto-Hide and how it reveals).
        let barMenu = NSMenu()
        if !groups.isEmpty {
            if let fg = frontBid.flatMap({ group(containing: $0) }) {
                barMenu.addItem(.sectionHeader(title: "Tab Location"))
                for (p, title) in [(TabPlacement.top, "Top"), (.left, "Left"), (.right, "Right")] {
                    barMenu.addItem(ActionItem(title, state: fg.placement == p ? .on : .off) { [weak fg] in
                        if let fg { Huddle.shared.setPlacement(fg, p) }
                    })
                }
            } else {
                barMenu.addItem(.sectionHeader(title: "Tab Location"))
                barMenu.addItem(disabledItem("Click a grouped app first"))
            }
            barMenu.addItem(.separator())
        }
        // The tab-switch animation: one toggle, no heading needed.
        barMenu.addItem(ActionItem("Animate Tab Switching", state: Prefs.animateTabs ? .on : .off) {
            Prefs.animateTabs.toggle()
        })
        barMenu.addItem(.separator())
        barMenu.addItem(.sectionHeader(title: "Vertical Tab Properties"))
        barMenu.addItem(ActionItem("Auto-Hide", state: Prefs.autoHide ? .on : .off) {
            let was = Prefs.autoHide
            Prefs.autoHide.toggle()
            Huddle.shared.applyBarSettings(autoHideWas: was)
        })
        barMenu.addItem(ActionItem("Fade In", state: Prefs.revealStyle == .fade ? .on : .off) {
            Prefs.revealStyle = .fade; Huddle.shared.applyBarSettings()
        })
        barMenu.addItem(ActionItem("Slide In", state: Prefs.revealStyle == .slide ? .on : .off) {
            Prefs.revealStyle = .slide; Huddle.shared.applyBarSettings()
        })
        barMenu.addItem(.separator())
        barMenu.addItem(.sectionHeader(title: "Tab Background"))
        barMenu.addItem(ActionItem("Liquid Glass", state: Prefs.background == .glass ? .on : .off) {
            Prefs.background = .glass; Huddle.shared.applyBackground()
        })
        barMenu.addItem(ActionItem("Color (\(Prefs.backgroundHex))…", state: Prefs.background == .color ? .on : .off) {
            Huddle.shared.pickBackgroundColor()
        })
        menu.addItem(submenuItem("Tab Bar", barMenu))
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
        let saved = groups.map {
            SavedGroup(title: $0.title, id: $0.id, members: $0.members, active: $0.active, frame: $0.frame,
                       split: $0.split.map { [$0.left, $0.right] }, ratio: $0.split.map { Double($0.ratio) },
                       placement: $0.placement == .top ? nil : $0.placement.rawValue, sidebarWidth: Double($0.sidebarWidth))
        }
        guard let data = try? JSONEncoder().encode(saved), data != lastSaved else { return }
        UserDefaults.standard.set(data, forKey: "groups")
        lastSaved = data
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: "groups"),
              let saved = try? JSONDecoder().decode([SavedGroup].self, from: data) else { return }
        lastSaved = data
        groups = saved.filter { $0.members.count >= 2 }.map {
            let g = TabGroup(id: $0.id, members: $0.members, active: min(max(0, $0.active), $0.members.count - 1), frame: nil)
            g.title = $0.title
            g.placement = $0.placement.flatMap(TabPlacement.init) ?? .top
            if let w = $0.sidebarWidth { g.sidebarWidth = Self.snapWidth(CGFloat(w)) }
            // Saved under a shorter tab bar (or none, or a narrower sidebar), the frame may reach into
            // the tabs' space.
            g.frame = $0.frame.map { Screens.clampBelowBar($0, previous: nil, room: g.room) }
            if let s = $0.split, s.count == 2 {
                g.split = Split(left: s[0], right: s[1], ratio: CGFloat(min(max($0.ratio ?? 0.5, 0.1), 0.9)))
                g.validateSplit()
            }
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
