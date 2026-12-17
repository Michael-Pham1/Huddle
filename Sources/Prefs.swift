import AppKit
import QuartzCore
import ApplicationServices
import Carbon.HIToolbox
import ServiceManagement
import UniformTypeIdentifiers

// MARK: - Preferences & layout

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

/// Height of the tab strip. Tabs are 6 pt shorter (30 pt), tall enough to hit easily.
let barHeight: CGFloat = 36
/// Tabs (and their highlight) are rectangles with rounded corners.
let tabRadius: CGFloat = 8
/// How round app windows' corners are (macOS doesn't say for another app's window). The bar's glass
/// reaches this far over the window and fills just the sliver outside the window's rounded corner, next to
/// the tabs (see TabBar.updateCornerMask).
let windowCorner: CGFloat = 16
/// macOS draws a window's dark outline just outside its frame (1 pt above it, measured). A docked sidebar
/// reaches this far past the window's top and bottom, so its top lines up with the outline, not 1 pt below.
let windowOutline: CGFloat = 1

/// Sidebar widths. Below `sidebarMinNamed` a resize snaps to the icons-only strip.
let sidebarIconsOnly: CGFloat = 52
let sidebarMinNamed: CGFloat = 110
let sidebarMax: CGFloat = 360
/// Sidebar rows show the window's title on a second line only when the sidebar is wider than this.
let sidebarMinTitles: CGFloat = 160
/// An icons-only sidebar grows to this width, over the window, while the pointer rests on it.
/// That's the titles width plus a column for the tab buttons (× and ↗, 18 pt each), so they sit beside the
/// names and titles instead of over them.
let tabButtonColumn: CGFloat = 2 * 18 + 6
let sidebarExpanded: CGFloat = sidebarMinTitles + tabButtonColumn

/// Space kept free next to a group's window for its tabs (above it, or beside it for a sidebar).
struct Room: Equatable {
    var top: CGFloat = 0
    var left: CGFloat = 0
    var right: CGFloat = 0
}
