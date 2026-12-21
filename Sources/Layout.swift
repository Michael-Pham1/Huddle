import AppKit

// MARK: - Layout (pure geometry)
//
// Everything in this file works only on the values passed in: no windows, apps, screens or settings are
// read here. The same input always gives the same answer, so it's covered by tests (./test.sh). The rest
// of the app gathers the inputs (TabGroup.layout, Screens.visibleAX…) and applies the results.
// Frames are in AX coordinates (top-left origin, y down) unless a name says otherwise.

/// Where a group's windows and tabs go, from the group's settings and state.
struct GroupLayout: Equatable {
    var placement: TabPlacement
    var sidebarWidth: CGFloat
    /// The Auto-Hide setting.
    var autoHide: Bool
    /// The focused tab is a side of the split and both sides can show.
    var splitShowing: Bool
    /// The split's divider (0…1 from the left), while both of its sides can show; nil otherwise.
    var splitRatio: CGFloat?
    /// The sidebar stays docked beside the old window until a pair finishes showing.
    var holdDock = false

    /// The sidebar sits next to the window. Otherwise it floats: with Auto-Hide, or while a split shows in a
    /// sidebar group (the pair takes the sidebar's space).
    var docked: Bool { placement.isSide && !splitShowing && !autoHide }
    /// The bar floats over the window and shows only while the pointer is at the window's edge.
    var autoHides: Bool { autoHide || (placement.isSide && splitShowing && !holdDock) }
    /// Space kept free above the window for the top bar (none when it auto-hides over the window).
    var reservedTop: CGFloat { autoHide ? 0 : barHeight }

    /// The space kept clear next to the window(s) on screen.
    var room: Room {
        switch placement {
        case .top: return Room(top: reservedTop)
        case .left: return Room(left: docked ? sidebarWidth : 0)
        case .right: return Room(right: docked ? sidebarWidth : 0)
        }
    }

    /// The window plus a sidebar beside it.
    func outer(of f: CGRect) -> CGRect {
        switch placement {
        case .top: return f
        case .left: return CGRect(x: f.minX - sidebarWidth, y: f.minY, width: f.width + sidebarWidth, height: f.height)
        case .right: return CGRect(x: f.minX, y: f.minY, width: f.width + sidebarWidth, height: f.height)
        }
    }
    /// The window frame that goes with `outer` (its inverse).
    func inner(of o: CGRect) -> CGRect {
        switch placement {
        case .top: return o
        case .left: return CGRect(x: o.minX + sidebarWidth, y: o.minY, width: o.width - sidebarWidth, height: o.height)
        case .right: return CGRect(x: o.minX, y: o.minY, width: o.width - sidebarWidth, height: o.height)
        }
    }

    /// The group frame leaves the sidebar's space out (a sidebar group without Auto-Hide). A split's pair
    /// then covers that space too.
    var frameExcludesSidebar: Bool { placement.isSide && !autoHide }
    /// Where a split's two windows go: the group frame, plus the sidebar's space in a sidebar group.
    func pairArea(of frame: CGRect) -> CGRect { frameExcludesSidebar ? outer(of: frame) : frame }
    /// The group frame that goes with a pair's area (the inverse of `pairArea`).
    func frame(forPairArea a: CGRect) -> CGRect { frameExcludesSidebar ? inner(of: a) : a }

    /// The group's footprint on screen: its frame plus the top bar's strip or a docked sidebar.
    func footprint(of f: CGRect) -> CGRect {
        if placement == .top { return CGRect(x: f.minX, y: f.minY - reservedTop, width: f.width, height: f.height + reservedTop) }
        return frameExcludesSidebar ? outer(of: f) : f
    }
    /// The group frame that goes with a footprint (the inverse of `footprint`).
    func frame(inFootprint o: CGRect) -> CGRect {
        if placement == .top { return CGRect(x: o.minX, y: o.minY + reservedTop, width: o.width, height: o.height - reservedTop) }
        return frameExcludesSidebar ? inner(of: o) : o
    }

    /// The split's two halves of the pair's area, while both sides can show.
    func splitSlots(in frame: CGRect) -> (left: CGRect, right: CGRect)? {
        guard let ratio = splitRatio else { return nil }
        let f = pairArea(of: frame)
        let leftW = (f.width * ratio).rounded()
        return (CGRect(x: f.minX, y: f.minY, width: leftW, height: f.height),
                CGRect(x: f.minX + leftW, y: f.minY, width: f.width - leftW, height: f.height))
    }
}

enum Geometry {
    /// Moves (and if needed shrinks) a window frame so its tabs fit next to it within `visible` (the
    /// screen's usable area).
    static func fit(_ r: CGRect, room: Room, in visible: CGRect) -> CGRect {
        var f = r
        let minTop = visible.minY + room.top
        if f.minY < minTop { f.origin.y = minTop }
        // Too low to shrink to what's left there: move it up.
        if visible.maxY - f.minY < 200 { f.origin.y = max(minTop, visible.maxY - f.height) }
        if f.maxY > visible.maxY { f.size.height = max(200, visible.maxY - f.minY) }
        let minX = visible.minX + room.left, maxX = visible.maxX - room.right
        if f.width > maxX - minX { f.size.width = max(200, maxX - minX) }
        if f.minX < minX { f.origin.x = minX }
        if f.maxX > maxX { f.origin.x = max(minX, maxX - f.width) }
        return f
    }

    /// A frame saved earlier: where it was, clear of its tabs, or back on screen if hardly any of it is there now
    /// (its display is gone).
    static func restored(_ f: CGRect, room: Room, in visible: CGRect) -> CGRect {
        let seen = f.intersection(visible)
        return seen.width < 100 || seen.height < 100 ? fit(f, room: room, in: visible)
                                                     : clear(f, previous: nil, room: room, in: visible)
    }

    /// Keeps a window clear of its tabs: its top edge below the tab bar, or its edge next to a sidebar
    /// out of the sidebar's space. If that edge was being dragged (the size changed and the opposite
    /// edge stayed put), the opposite edge is kept; otherwise the window shifts.
    static func clear(_ f: CGRect, previous: CGRect?, room: Room, in v: CGRect) -> CGRect {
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

    /// A sidebar width as saved. Two widths only (the owner's call): the icon strip, or the narrowest that
    /// shows window titles. A drag lets go closer to one or the other.
    static func snapWidth(_ w: CGFloat) -> CGFloat {
        w < (sidebarIconsOnly + sidebarMinTitles) / 2 ? sidebarIconsOnly : sidebarMinTitles
    }

    /// The narrowest a split's side may get: its app's minimum (0 = not known yet), and never under 200 pt,
    /// so a drag can't squeeze a side to nothing.
    static func splitMinimum(_ appMinimum: CGFloat) -> CGFloat { max(appMinimum, 200) }

    /// Keeps the divider where neither side is narrower than its minimum. 0.5 when they can't both fit.
    static func clampedRatio(_ ratio: CGFloat, width: CGFloat, minLeft: CGFloat, minRight: CGFloat) -> CGFloat {
        guard width > 0 else { return ratio }
        let lo = splitMinimum(minLeft) / width, hi = 1 - splitMinimum(minRight) / width
        guard lo <= hi else { return 0.5 }
        return min(max(ratio, lo), hi)
    }

    /// Whether `region` is mostly hidden by `frames`: any one of them covers more than `share` of it.
    static func isCovered(_ region: CGRect, by frames: some Sequence<CGRect>, share: CGFloat = 0.3) -> Bool {
        guard region.width > 0, region.height > 0 else { return false }
        let threshold = region.width * region.height * share
        return frames.contains { f in
            let i = f.intersection(region)
            return !i.isNull && i.width * i.height > threshold
        }
    }

    /// Whether the tabs are covered, by a window of another group or one in no group. They only differ while a
    /// sidebar is expanded on hover: another group taking its place hides all of it, but a loose window that was
    /// already beside the `strip` it takes at rest must not hide it just because it grew over that window.
    static func tabsCovered(panel: CGRect, strip: CGRect, byGrouped grouped: [CGRect], byLoose loose: [CGRect]) -> Bool {
        isCovered(panel, by: grouped) || isCovered(strip, by: loose)
    }

    /// The part of an expanded sidebar's panel that it takes at rest: `width` from its outer edge.
    static func restingStrip(_ panel: CGRect, _ placement: TabPlacement, width: CGFloat) -> CGRect {
        let w = min(width, panel.width)
        return CGRect(x: placement == .right ? panel.maxX - w : panel.minX, y: panel.minY, width: w, height: panel.height)
    }

    /// Only the window's edge next to the sidebar moved between `s` and `l` (its other edges stayed put).
    static func isSidebarEdgeDrag(_ placement: TabPlacement, from s: CGRect, to l: CGRect) -> Bool {
        let left = placement == .left
        let edgeMoved = left ? abs(l.minX - s.minX) > 0.5 : abs(l.maxX - s.maxX) > 0.5
        let otherEdge = left ? abs(l.maxX - s.maxX) : abs(l.minX - s.minX)
        return edgeMoved && otherEdge < 1 && abs(l.minY - s.minY) < 1 && abs(l.maxY - s.maxY) < 1
    }

    /// The split's swap/unsplit pill, on the seam between the pair's two tabs (Cocoa coordinates, y up).
    /// Top bar: centred on the gap between the tabs, hanging half below the bar's bottom edge (`barBottom`),
    /// so it covers no icon or hover button. Sidebar: on the line between the two rows, centred on the rows'
    /// hover-button column (`buttonColumnX`). Kept inside `bounds` (a bar floating over its window has no
    /// room below it).
    static func seamPill(_ a: CGRect, _ b: CGRect, vertical: Bool, buttonColumnX: CGFloat, barBottom: CGFloat,
                         size: CGSize, in bounds: CGRect) -> CGRect {
        var r: CGRect
        if vertical {
            let upper = a.midY > b.midY ? a : b, lower = upper == a ? b : a
            r = CGRect(x: buttonColumnX - size.width / 2, y: (upper.minY + lower.maxY) / 2 - size.height / 2,
                       width: size.width, height: size.height)
        } else {
            let left = a.midX < b.midX ? a : b, right = left == a ? b : a
            r = CGRect(x: (left.maxX + right.minX) / 2 - size.width / 2, y: barBottom - size.height / 2,
                       width: size.width, height: size.height)
        }
        r.origin.x = min(max(r.minX, bounds.minX), bounds.maxX - r.width)
        r.origin.y = min(max(r.minY, bounds.minY), bounds.maxY - r.height)
        return CGRect(x: r.minX.rounded(), y: r.minY.rounded(), width: r.width, height: r.height)
    }

    /// The "can't fit" notice (Cocoa screen coordinates, y up), kept within `screen`. Top bar: under the tab
    /// it's about, clear of the pill that hangs below the bar. Sidebar: level with the row, but centred over
    /// the window (`window`), so it doesn't touch a sidebar that's expanded on hover.
    static func noticeFrame(anchor: CGRect, size: CGSize, placement: TabPlacement, window: CGRect?, screen: CGRect) -> CGRect {
        var r = CGRect(origin: .zero, size: size)
        if placement == .top {
            r.origin = CGPoint(x: anchor.midX - size.width / 2, y: anchor.minY - 16 - size.height)
        } else {
            let gap: CGFloat = 24
            let fallback = placement == .left ? anchor.maxX + gap : anchor.minX - gap - size.width
            r.origin = CGPoint(x: window.map { $0.midX - size.width / 2 } ?? fallback, y: anchor.midY - size.height / 2)
        }
        r.origin.x = max(screen.minX, min(r.minX, screen.maxX - r.width))
        r.origin.y = max(screen.minY, min(r.minY, screen.maxY - r.height))
        return CGRect(x: r.minX.rounded(), y: r.minY.rounded(), width: r.width, height: r.height)
    }
}

/// Where a tab bar's panel goes for its window, and where its glass sits inside the panel.
struct BarFrame: Equatable {
    /// The panel, AX coordinates.
    var panel: CGRect
    /// Floating over the window (Auto-Hide, no room above, or a floating sidebar) rather than beside it.
    var overlay: Bool
    var radius: CGFloat
    /// The glass inside the panel (Cocoa coordinates, y up) while shown, and where it slides to when hidden
    /// (just outside the panel, which clips it).
    var glassShown: NSRect
    var glassHidden: NSRect

    /// How far a glass edge runs on past the panel's edge to look square there (the panel clips it).
    static let squareOverrun: CGFloat = 14

    /// A docked sidebar's glass: square on the window's side (it runs on past the panel's edge there, which
    /// clips it), rounded on the outside.
    static func dockedGlass(_ placement: TabPlacement, width w: CGFloat, height h: CGFloat) -> NSRect {
        NSRect(x: placement == .left ? 0 : -squareOverrun, y: 0, width: w + windowCorner + squareOverrun, height: h)
    }

    /// - Parameters:
    ///   - window: the window(s) the tabs go with.
    ///   - sideWidth: the sidebar's own width; `shownWidth` is wider while expanded on hover.
    ///   - floats: the group auto-hides (`GroupLayout.autoHides`).
    ///   - autoHide: the Auto-Hide setting (a top bar always floats then).
    ///   - visibleTop: the top of the screen's usable area (below the menu bar), if known.
    static func compute(window: CGRect, placement: TabPlacement, sideWidth: CGFloat, shownWidth sw: CGFloat,
                        expanding: Bool, floats: Bool, autoHide: Bool, visibleTop: CGFloat?) -> BarFrame {
        if placement.isSide && !floats {
            // Docked: as wide as it shows, from its outer edge, plus `windowCorner` over the window's edge to
            // fill its rounded corners (not while expanded: it covers that anyway).
            let outer = placement == .left ? window.minX - sideWidth : window.maxX + sideWidth
            let pw = expanding ? sw : sw + windowCorner
            // As tall as the window with its outline, which macOS draws just outside the frame.
            let panel = CGRect(x: placement == .left ? outer : outer - pw, y: window.minY - windowOutline, width: pw,
                               height: window.height + 2 * windowOutline)
            let shown = expanding ? NSRect(origin: .zero, size: panel.size) : dockedGlass(placement, width: sw, height: panel.height)
            return BarFrame(panel: panel, overlay: false, radius: 12, glassShown: shown, glassHidden: shown)
        }
        if placement.isSide {
            // Floating over the window's edge, flush with its top, side and bottom: the spot the docked sidebar
            // takes (a pair's area starts where the docked sidebar's outer edge was), so the rows don't shift
            // when it switches. The panel reaches from the window's edge, so a slide comes out of it.
            let panel = CGRect(x: placement == .left ? window.minX : window.maxX - sw, y: window.minY,
                               width: sw, height: max(100, window.height))
            let shown = NSRect(x: 0, y: 0, width: sw, height: panel.height)
            // Parked 8 pt past the panel's edge: the glass draws a rim just outside its bounds, which
            // otherwise showed as a 1 px dark line on the window's edge.
            let hidden = shown.offsetBy(dx: placement == .left ? -(sw + 8) : sw + 8, dy: 0)
            return BarFrame(panel: panel, overlay: true, radius: 12, glassShown: shown, glassHidden: hidden)
        }
        let h = barHeight
        var top = window.minY - h
        if let visibleTop { top = max(top, visibleTop) }
        if autoHide || top > window.minY - h {
            // A pill over the window's top edge. The panel reaches up to the window's top edge, so a slide
            // comes down out of it.
            let inset: CGFloat = 4
            let panel = CGRect(x: window.minX + 8, y: window.minY, width: max(120, window.width - 16), height: h + inset)
            let shown = NSRect(x: 0, y: 0, width: panel.width, height: h)
            return BarFrame(panel: panel, overlay: true, radius: h / 2, glassShown: shown,
                            glassHidden: shown.offsetBy(dx: 0, dy: h + inset + 8))      // past the edge, rim included
        }
        // Above the window, plus `windowCorner` over its top edge. Square bottom corners where it meets the
        // window: the glass runs on past the panel's bottom edge.
        let panel = CGRect(x: window.minX, y: top, width: window.width, height: h + windowCorner)
        let shown = NSRect(x: 0, y: -squareOverrun, width: panel.width, height: panel.height + squareOverrun)
        return BarFrame(panel: panel, overlay: false, radius: 12, glassShown: shown, glassHidden: shown)
    }
}

/// Where everything in a sidebar goes, inside the part of the panel it shows in (container coordinates, y up):
/// the group's name (if it has one), a row per tab, "Add Window", then at the bottom the group switcher and
/// the width buttons. Those are two vertical lists in every mode, each under a divider band whose line
/// carries its header ("GROUPS ────") when names show, so strip and expanded have the same height.
struct SidebarLayout: Equatable {
    /// A divider band above each footer list, with its line halfway.
    static let switcherPad: CGFloat = 17
    /// The "Groups" and "Tab Size" headers on the lines.
    static let headerHeight: CGFloat = 11
    /// The width and switcher buttons' rows, and the space between them.
    static let buttonSize: CGFloat = 28
    static let buttonGap: CGFloat = 2
    /// Rows stop 8 pt short of the window's edge, so its resize zone can't take their clicks.
    static let toWindow: CGFloat = 8
    static let toOuter: CGFloat = 6

    /// Between two rows.
    var gap: CGFloat = 2
    /// Too narrow for names: icons only, each row the size it has in the icons-only strip.
    var iconOnly = false
    /// Expanded on hover: the icons-only strip's row width, which the rows keep their icons in (0 otherwise).
    var iconStrip: CGFloat = 0
    /// Wide enough for window titles under the app names.
    var showsSubtitles = false
    var rowX: CGFloat = 0
    var rowW: CGFloat = 0
    var rowH: CGFloat = 40
    /// The first row's top edge.
    var tabsTop: CGFloat = 0
    /// The group's name; nil when it's hidden (no name, icons only).
    var name: CGRect?
    /// Expanded on hover: the line between "Add Window" and the name, which moves below the rows.
    var nameDivider: CGRect?
    /// "Add Window", as tall as a row.
    var add = CGRect.zero
    /// The footer's rows: a 28 pt square in the icons-only strip, the full row width when names show.
    var sizeButtons: [CGRect] = []
    var switcher: [CGRect] = []
    /// The line above the width buttons (always), and above the switcher (nil without one).
    var sizeDivider = CGRect.zero
    var switcherDivider: CGRect?
    /// The headers on those lines; nil in the icons-only strip (just the line there), or without a switcher.
    var sizeHeader: CGRect?
    var groupsHeader: CGRect?

    /// The row for tab `i`.
    func slot(_ i: Int) -> CGRect {
        CGRect(x: rowX, y: tabsTop - CGFloat(i + 1) * rowH - CGFloat(i) * gap, width: rowW, height: rowH)
    }

    /// - Parameters:
    ///   - area: the part of the panel the sidebar shows in (its shown width, at the panel's outer edge).
    ///   - expanding: laid out wide for hover-expand, over the window.
    ///   - headerWidths: the "Groups" and "Tab Size" headers' text widths.
    static func compute(area a: CGRect, placement: TabPlacement, tabCount: Int, hasName: Bool, expanding: Bool,
                        switcherCount: Int, sizeButtonCount: Int, headerWidths: (groups: CGFloat, size: CGFloat),
                        gap: CGFloat) -> SidebarLayout {
        var l = SidebarLayout()
        l.gap = gap
        let iconOnly = a.width < sidebarMinNamed
        l.iconOnly = iconOnly
        l.showsSubtitles = a.width >= sidebarMinTitles
        l.rowX = a.minX + (placement == .left ? toOuter : toWindow)
        l.rowW = max(20, a.width - toOuter - toWindow)
        // Expanded on hover, the rows keep the icons-only strip's spots and sizes and just grow sideways:
        // no group name pushing them down, icons where they were.
        l.iconStrip = expanding ? sidebarIconsOnly - toOuter - toWindow : 0
        var y = a.maxY - 8
        if hasName, !iconOnly, !expanding {
            let h: CGFloat = 28
            l.name = CGRect(x: l.rowX, y: y - h, width: l.rowW, height: h)
            y -= h + 4
        }
        let n = CGFloat(tabCount)
        // "Add Window" is as tall as an app row, so its hover fill is the same squarish shape.
        var addH: CGFloat = 40
        var h: CGFloat = 40
        // The footer, bottom up: the width buttons, a divider band, then (with two or more groups) the
        // switcher and another band. The same height in every mode, so nothing moves when the strip expands.
        let bs = buttonSize, bGap = buttonGap
        func listHeight(_ n: Int) -> CGFloat { n == 0 ? 0 : CGFloat(n) * bs + CGFloat(n - 1) * bGap }
        let footer = listHeight(sizeButtonCount) + 8 + switcherPad + (switcherCount == 0 ? 0 : listHeight(switcherCount) + switcherPad)
        // Lots of tabs: rows get shorter rather than running off the bottom (no scrolling for now).
        let avail = y - 8 - addH - gap - footer
        if n > 0, n * (h + gap) > avail { h = max(30, floor(avail / n - gap)) }
        l.rowH = h
        addH = h
        // Icons only: each row (and the highlight) keeps the size it has in the icons-only strip, at the
        // outer edge, instead of stretching into a wide rectangle while the sidebar is dragged wider or
        // narrower.
        if iconOnly {
            let w = min(l.rowW, sidebarIconsOnly - toOuter - toWindow)
            if placement == .right { l.rowX += l.rowW - w }
            l.rowW = w
        }
        l.tabsTop = y
        let rowX = l.rowX, rowW = l.rowW
        let plusY = y - n * (h + gap) - addH
        l.add = CGRect(x: rowX, y: plusY, width: rowW, height: addH)
        // Expanded on hover: the group's name goes under the last row, below a thin line, so the rows above
        // stay where they are in the strip.
        if expanding && !iconOnly && hasName {
            let nh: CGFloat = 28
            l.nameDivider = CGRect(x: rowX + 6, y: plusY - 7, width: max(0, rowW - 12), height: 1)
            l.name = CGRect(x: rowX, y: plusY - 12 - nh, width: rowW, height: nh)
        }
        // Each list: rows top down from its band's bottom edge. Icons only, a square centred in the row;
        // with names, the whole row, so the fill spans it like a tab row's.
        func list(_ n: Int, top: CGFloat) -> [CGRect] {
            (0..<n).map { i in
                let y = top - CGFloat(i + 1) * bs - CGFloat(i) * bGap
                return iconOnly ? CGRect(x: rowX + (rowW - bs) / 2, y: y, width: bs, height: bs)
                                : CGRect(x: rowX, y: y, width: rowW, height: bs)
            }
        }
        // A band's line, at its middle: short and centred in the strip; with names, after the header at the
        // left, running to the right end.
        func band(bottom: CGFloat, headerWidth: CGFloat) -> (line: CGRect, header: CGRect?) {
            let mid = bottom + (switcherPad / 2).rounded(.down)
            if iconOnly {
                let lw = bs - 8
                return (CGRect(x: (rowX + (rowW - lw) / 2).rounded(), y: mid, width: lw, height: 1), nil)
            }
            let header = CGRect(x: (rowX + 6).rounded(), y: (mid + 0.5 - headerHeight / 2).rounded(),
                                width: headerWidth.rounded(.up), height: headerHeight)
            let lx = header.maxX + 4
            return (CGRect(x: lx, y: mid, width: max(0, rowX + rowW - 6 - lx), height: 1), header)
        }
        let sizeTop = a.minY + 8 + listHeight(sizeButtonCount)
        l.sizeButtons = list(sizeButtonCount, top: sizeTop)
        (l.sizeDivider, l.sizeHeader) = band(bottom: sizeTop, headerWidth: headerWidths.size)
        if switcherCount > 0 {
            let top = sizeTop + switcherPad + listHeight(switcherCount)
            l.switcher = list(switcherCount, top: top)
            let b = band(bottom: top, headerWidth: headerWidths.groups)
            l.switcherDivider = b.line
            l.groupsHeader = b.header
        }
        return l
    }
}
