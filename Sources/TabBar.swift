import AppKit
import QuartzCore
import ApplicationServices
import Carbon.HIToolbox
import ServiceManagement
import UniformTypeIdentifiers

// MARK: - Tab bar (a glass strip that sits on top of the group's window)

final class TabBar: NSPanel, NSTextFieldDelegate {
    weak var group: TabGroup?

    /// When the layout changes, reuse each view whose tab is still here.
    private struct LayoutKey: Equatable {
        var title: String?
        var tabs: [Tab]
        var left: Tab?
        var right: Tab?
        var placement: TabPlacement
    }
    private var layoutKey: LayoutKey?
    private var activeTab: UUID?
    private var pair: [UUID] = []            // the group's split (left, right), if any
    private var pairLive = false             // both sides are on screen
    private var background: NSView              // the glass (or solid color); it can slide within the panel (Auto-Hide → Slide)
    private let root = BarContent()              // the panel's content: clear, holds the glass
    private let container: BarContent
    private let highlight = FillView()
    private let pairOutline = FillView()     // joins a split's two tabs while another tab is showing
    private let pill = SeamPill()            // the split's swap and unsplit buttons, on the seam (see updatePill)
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
    /// Hover to expand (see HoverExpander): the icons-only strip it watches, and the expander.
    private let hoverZone = HoverZone()
    private lazy var expander = makeExpander()
    /// Laid out wide for hover-expand, over the window.
    private var expanding: Bool { expander.isOut }
    private let nameDivider = FillView()     // expanded: the line between the last row and the group's name
    private var nameField: NSTextField?      // renaming the group in place, over its name
    private let nameBox = FillView()         // the field's rounded background, with room around the text
    /// At the sidebar's bottom: switch between icons only and names with window titles.
    private let sizeButtons = [
        SidebarSizeButton(symbol: "square.grid.2x2", width: sidebarIconsOnly, tip: "Icons only"),
        SidebarSizeButton(symbol: "text.alignleft", width: sidebarMinTitles, tip: "Names and window titles"),
    ]
    /// The group switcher: every group, in the menu's order, this bar's own highlighted. Shown with two or
    /// more groups. Top bar: after the group's name, before the tabs. Sidebar: at the bottom above the width
    /// buttons, in a row when wide and stacked in the icons-only strip.
    private var switchButtons: [GroupSwitchButton] = []
    private struct SwitcherItem: Equatable {
        let id: UUID
        let name: String
        let symbol: String?
    }
    private var switcherItems: [SwitcherItem] = []
    private let switcherDivider = FillView()
    /// Sidebar: room above and below the switcher, with its line halfway.
    private let switcherPad: CGFloat = 17
    private let sizeDivider = FillView()         // sidebar: between the switcher and the width buttons
    /// Sidebar with names showing (wide, or expanded on hover): what the two button rows at the bottom are.
    private let groupsHeader = TabBar.footerHeader("Groups")
    private let sizeHeader = TabBar.footerHeader("Tab Size")
    private static let footerHeaderH: CGFloat = 15
    private static func footerHeader(_ text: String) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = .systemFont(ofSize: 10, weight: .semibold)
        l.textColor = .secondaryLabelColor
        l.isHidden = true
        return l
    }
    private var lastWindowFrame: CGRect?
    /// Whether the tab views were built as sidebar rows (nil before the first build).
    private var viewsVertical: Bool?
    /// The Space Huddle last put the panel on (nil once it's ordered out).
    var space: UInt64?
    /// The width the sidebar shows at: its own, or wider while expanded on hover.
    private var shownWidth: CGFloat { expanding ? max(sideWidth, expander.width) : sideWidth }

    /// Glass or the solid color (Prefs.background) holding `content`, for the split's seam pill and notice.
    static func makeBackground(_ content: NSView, radius: CGFloat) -> NSView {
        guard Prefs.background == .color else { return makeGlass(content, radius: radius) }
        // Sized to the content before it goes in, so the autoresizing that follows keeps the two the same size.
        let solid = SolidBackground(frame: NSRect(origin: .zero, size: content.frame.size))
        content.frame.origin = .zero
        solid.layer?.backgroundColor = (NSColor(hex: Prefs.backgroundHex) ?? NSColor(white: 0.12, alpha: 1)).cgColor
        solid.layer?.cornerRadius = radius
        content.autoresizingMask = [.width, .height]
        solid.addSubview(content)
        return solid
    }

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
        super.init(contentRect: NSRect(x: 0, y: 0, width: 400, height: barHeight),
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
        hoverZone.onHover = { [weak self] in self?.expander.pointerArrived() }
        hoverZone.onExit = { [weak self] in self?.expander.cancelWait() }
        root.addSubview(hoverZone)
        nameDivider.color = NSColor.labelColor.withAlphaComponent(0.15)
        nameDivider.isHidden = true
        container.addSubview(nameDivider)
        switcherDivider.color = NSColor.labelColor.withAlphaComponent(0.15)
        switcherDivider.radius = 0.5
        switcherDivider.isHidden = true
        container.addSubview(switcherDivider)
        sizeDivider.color = switcherDivider.color
        sizeDivider.radius = 0.5
        sizeDivider.isHidden = true
        container.addSubview(sizeDivider)
        container.addSubview(groupsHeader)
        container.addSubview(sizeHeader)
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
        pill.isHidden = true
        pill.onSwap = { [weak self] in if let g = self?.group { Huddle.shared.swapSides(g) } }
        pill.onUnsplit = { [weak self] in if let g = self?.group { Huddle.shared.unsplit(g) } }
        pill.onExit = { [weak self] in self?.updatePill() }
        root.addSubview(pill)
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
        pill.applyBackground()
        layoutTabs()
    }

    // MARK: Content

    func update(_ g: TabGroup) {
        group = g
        guard draggingTab == nil else { return }      // don't rebuild under a tab being dragged
        // Keep surviving views in place even when a tab closes. Hover state and a click in progress
        // belong to the view, and the highlight has a frame to animate from.
        let key = LayoutKey(title: g.title, tabs: g.tabs, left: g.split?.left, right: g.split?.right, placement: g.placement)
        let switcherChanged = updateSwitcher(g)
        if key != layoutKey {
            let oldKey = layoutKey
            placement = g.placement
            layoutKey = key
            reconcileViews(g, oldKey: oldKey)
            return
        }
        if switcherChanged { layoutTabs() }
        // Same key, so the tab views are the group's tabs, in order.
        for (i, view) in tabViews.enumerated() { view.apply(Self.state(at: i, in: g)) }
        let splitShowing = g.isSplitShowing
        if g.activeTab?.id != activeTab || splitShowing != pairLive {
            pairLive = splitShowing
            setActive(g.activeTab?.id, animated: true)
        }
    }

    /// Rebuilds the switcher's buttons when the groups (or their names or icons) change. Returns true then.
    private func updateSwitcher(_ g: TabGroup) -> Bool {
        let nonempty = Huddle.shared.nonemptyGroups
        let all = nonempty.count >= 2 ? nonempty : []
        guard all.count != switcherItems.count || !zip(all, switcherItems).allSatisfy({ group, item in
            group.id == item.id && group.symbol == item.symbol && group.name == item.name
        }) else { return false }
        switcherItems = all.map { SwitcherItem(id: $0.id, name: $0.name, symbol: $0.symbol) }
        switchButtons.forEach { $0.removeFromSuperview() }
        switchButtons = zip(all, switcherItems).map { other, item in
            let b = GroupSwitchButton(group: other)
            b.selected = other === g
            b.toolTip = other === g ? "\(item.name) (this group)" : "Go to \(item.name)  ⌘⇧J / ⌘⇧K"
            if other !== g { b.onClick = { [weak other] in if let other { Huddle.shared.goTo(other) } } }
            b.menuProvider = { [weak other] in other.map { Huddle.shared.groupIconMenu($0) } ?? NSMenu() }
            container.addSubview(b)
            return b
        }
        switcherDivider.isHidden = switchButtons.isEmpty
        return true
    }

    private static func state(at i: Int, in g: TabGroup) -> TabView.State {
        let t = g.tabs[i], position = g.appPositions[i]
        let bid = t.bid
        let running = Apps.running(bid) != nil
        let waiting = t.wid == nil
        let name = Apps.name(bid)
        let opening = g.opening == t
        let tip = opening ? "Opening \(name)…"
            : !running ? "\(name) isn't open. Click to open it."
            : waiting ? "Waiting for a \(name) window." : "\(name) — \(t.shownTitle ?? "Untitled Window")"
        let subtitle = g.placement.isSide && running && !waiting ? t.shownTitle : nil
        return TabView.State(title: g.tabLabel(at: i, appName: name), subtitle: subtitle, dimmed: waiting, opening: opening,
                             badge: position.showsUnreadBadge ? DockBadges.current[bid] : nil,
                             iconNumber: position.iconNumber, tooltip: tip, canCloseWindow: running && !waiting)
    }

    private func reconcileViews(_ g: TabGroup, oldKey: LayoutKey?) {
        // Compared with the views themselves, not the old key: Tab Location clears the key (`invalidate`),
        // and the sidebar's rows (and its hidden name) used to stay on the top bar after a switch.
        let changedOrientation = viewsVertical.map { $0 != vertical } ?? false
        viewsVertical = vertical
        if changedOrientation {
            tabViews.forEach { $0.removeFromSuperview() }
            tabViews.removeAll()
            nameView?.removeFromSuperview()
            nameView = nil
            plusView?.removeFromSuperview()
            plusView = nil
        }
        pair = g.split.map { [$0.left.id, $0.right.id] } ?? []

        if let title = g.title {
            let state = TabView.State(title: title, tooltip: "Click to rename this group")
            if let nameView {
                nameView.apply(state)
            } else {
                let n = TabView(kind: .name, vertical: vertical, state: state)
                n.onClick = { [weak g] in if let g { Huddle.shared.rename(g) } }
                n.menuProvider = { [weak g] in g.map { Huddle.shared.tabMenu($0, $0.activeIndex) } ?? NSMenu() }
                container.addSubview(n)
                nameView = n
            }
        } else {
            nameView?.removeFromSuperview()
            nameView = nil
        }
        var remaining = Dictionary(uniqueKeysWithValues: tabViews.compactMap { view in view.tabID.map { ($0, view) } })
        tabViews = g.tabs.enumerated().map { i, tab in
            let state = Self.state(at: i, in: g)
            if let view = remaining.removeValue(forKey: tab.id) {
                view.apply(state)
                return view
            }
            let t = TabView(kind: .tab, tabID: tab.id, icon: Apps.icon(tab.bid), vertical: vertical, state: state)
            t.onClick = { [weak g] in
                guard let g, let i = g.tabs.firstIndex(of: tab) else { return }
                Huddle.shared.switchTo(g, i, activate: true)
            }
            t.onOptionClick = { [weak g] in if let g { Huddle.shared.optionClick(tab, in: g) } }
            t.onRemove = { [weak g] in if let g { Huddle.shared.remove(tab, from: g) } }
            t.onCloseWindow = { [weak g] in if let g { Huddle.shared.closeWindow(tab, in: g) } }
            t.menuProvider = { [weak g] in
                guard let g, let i = g.tabs.firstIndex(of: tab) else { return NSMenu() }
                return Huddle.shared.tabMenu(g, i)
            }
            t.onDragBegan = { [weak self] in self?.dragBegan($0, $1) }
            t.onDragMoved = { [weak self] in self?.dragMoved($0, $1) }
            t.onDragEnded = { [weak self] in self?.dragEnded($0, $1) }
            t.onHoverChange = { [weak self] in self?.updatePill() }
            container.addSubview(t)
            return t
        }
        remaining.values.forEach { $0.removeFromSuperview() }
        if plusView == nil { addPlus(for: g) }
        pairLive = g.isSplitShowing
        layoutTabs(updateHighlight: false)
        setActive(g.activeTab?.id, animated: oldKey != nil && !changedOrientation)
    }

    private func addPlus(for g: TabGroup) {
        let plus = vertical
            ? TabView(kind: .add, icon: Self.plusSymbol, vertical: true, state: .init(title: "Add Window", tooltip: "Add a window to this group"))
            : TabView(kind: .add, state: .init(title: "+", tooltip: "Add a window to this group"))
        plus.onClick = { [weak g, weak plus] in
            guard let g, let plus, let window = plus.window else { return }
            let x = plus.vertical ? plus.bounds.midX : plus.bounds.minX
            let p = window.convertPoint(toScreen: plus.convert(NSPoint(x: x, y: plus.vertical ? -2 : 0), to: nil))
            popUpBarMenu(Huddle.shared.addMenu(g), at: p)
        }
        container.addSubview(plus)
        plusView = plus
    }

    private func setActive(_ id: UUID?, animated: Bool) {
        activeTab = id
        let pairShowing = pairLive
        for t in tabViews {
            t.active = t.tabID == id
            t.shown = pairShowing && t.tabID != id && t.tabID.map(pair.contains) == true
        }
        placeHighlight(animated: animated)
    }

    /// The frame spanning a split's two tabs (they're always next to each other).
    private func pairRect() -> NSRect? {
        let idx = tabViews.indices.filter { tabViews[$0].tabID.map(pair.contains) == true }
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
        guard let i = tabViews.firstIndex(where: { $0.tabID == activeTab }) else { highlight.isHidden = true; return }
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

    // MARK: Split controls

    /// The seam pill shows while either tab of the split shows its hover buttons (after the same 0.75 s
    /// rest, or at once in the hover-expanded strip), and stays while the pointer is on it or back on either
    /// tab of the pair. Never in the icons-only strip (no buttons there), mid-drag or while the bar is hidden.
    private func updatePill() {
        let idx = tabViews.indices.filter { tabViews[$0].tabID.map(pair.contains) == true }
        var on = false
        if idx.count == 2, !tabViews[idx[0]].iconOnly, draggingTab == nil, revealed, !dragHidden, !occluded, isVisible {
            if idx.contains(where: { tabViews[$0].buttonsShown }) {
                on = true
            } else if !pill.isHidden {
                let p = root.convert(mouseLocationOutsideOfEventStream, from: nil)
                on = pill.frame.contains(p) || idx.contains { root.convert(slotFrame($0), from: container).contains(p) }
            }
        }
        if on {
            let a = root.convert(slotFrame(idx[0]), from: container), b = root.convert(slotFrame(idx[1]), from: container)
            let barBottom = root.convert(NSPoint(x: 0, y: container.bounds.height - barHeight), from: container).y
            pill.vertical = vertical
            pill.frame = Geometry.seamPill(a, b, vertical: vertical, buttonColumnX: a.maxX - TabView.buttonColumnInset,
                                           barBottom: barBottom, size: SeamPill.size, in: root.bounds)
        }
        guard on == pill.isHidden else { if on { updateCornerMask() }; return }
        pill.isHidden = !on
        updateCornerMask()
    }

    /// A split that can't fit: the tab you tried shakes and a short notice says why (SplitNotice).
    func refuseSplit(_ why: String, tab id: UUID) {
        guard isVisible, revealed, !dragHidden, !occluded, let t = tabViews.first(where: { $0.tabID == id }) else { return }
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            // Side to side and settling, like a wrong password. Core Animation runs it; nothing per frame here.
            let shake = CAKeyframeAnimation(keyPath: "transform.translation.x")
            shake.values = [0, -7, 6, -5, 4, -2, 0]
            shake.duration = 0.35
            shake.isAdditive = true
            t.wantsLayer = true
            t.layer?.add(shake, forKey: "shake")
        }
        SplitNotice.show(why, anchor: convertToScreen(t.convert(t.bounds, to: nil)), window: group?.frame.map(Screens.flip),
                         placement: placement, bar: self)
    }

    /// The tabs' strip or the sidebar on screen, without the reach over the window's corners.
    var tabsScreenRect: NSRect {
        if placement == .top && !overlayMode { return NSRect(x: frame.minX, y: frame.maxY - barHeight, width: frame.width, height: barHeight) }
        return convertToScreen(root.convert(background.frame, to: nil)).intersection(frame)
    }

    private static let plusSymbol = NSImage(systemSymbolName: "plus", accessibilityDescription: "Add Window")?
        .withSymbolConfiguration(.init(pointSize: 11, weight: .medium))

    private func slotFrame(_ i: Int) -> NSRect {
        if vertical {
            return NSRect(x: rowX, y: tabsTop - CGFloat(i + 1) * rowH - CGFloat(i) * gap, width: rowW, height: rowH)
        }
        let h = barHeight - 6
        return NSRect(x: tabsStartX + CGFloat(i) * (tabW + gap), y: container.bounds.height - barHeight + 3, width: tabW, height: h)
    }

    private func layoutTabs(updateHighlight: Bool = true) {
        container.frame = background.bounds
        if !vertical {
            sizeButtons.forEach { $0.isHidden = true }
            sizeDivider.isHidden = true
            groupsHeader.isHidden = true
            sizeHeader.isHidden = true
        }
        if vertical { layoutVertical() } else { layoutHorizontal() }
        if updateHighlight, draggingTab == nil { placeHighlight(animated: false) }
        if let o = dropOverlay { o.frame = dropRect(); layoutDropLabel(o) }
        if !pill.isHidden { updatePill() }
    }

    /// While the window's edge next to the sidebar is dragged: lays the rows out for `w`. A docked
    /// sidebar's outer edge stays put and the panel follows the new width.
    func setLiveWidth(_ w: CGFloat) {
        expander.collapse()
        guard placement.isSide, abs(w - sideWidth) >= 0.5 else { return }
        sideWidth = w
        if !overlayMode {
            // The outer edge stays put; the panel and its glass follow the new width.
            var r = frame
            let pw = w + windowCorner
            if placement == .left { r.size.width = pw } else { r.origin.x = r.maxX - pw; r.size.width = pw }
            setFrame(r, display: true)
            glassShown = BarFrame.dockedGlass(placement, width: w, height: r.height)
            glassHidden = glassShown
            background.frame = glassShown
            updateCornerMask()
        }
        layoutTabs()
    }

    /// Trims the panel to the tabs plus, where they meet the window, the slivers outside the window's two
    /// rounded corners there, so the glass fills those corners instead of showing what's behind. None while
    /// the bar floats over the window or is expanded on hover. The split's seam pill, hanging below the top
    /// bar, is let through too while it shows.
    private func updateCornerMask() {
        root.wantsLayer = true
        let b = root.bounds
        let r = windowCorner
        guard !overlayMode, !expanding, b.width > r, b.height > r else { root.layer?.mask = nil; return }
        let p = CGMutablePath()
        var path: CGPath = p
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
            if !pill.isHidden {
                let h = pill.frame.height / 2
                path = path.union(CGPath(roundedRect: pill.frame, cornerWidth: h, cornerHeight: h, transform: nil))
            }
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
        m.path = path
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

    /// Sidebar: the group's name (if it has one), then a row per tab, then "Add Window".
    private func layoutVertical() {
        let a = sideArea()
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
                let h: CGFloat = 28
                nameView.frame = NSRect(x: rowX, y: y - h, width: rowW, height: h)
                y -= h + 4
            }
        }
        let n = CGFloat(tabViews.count)
        // "Add Window" is as tall as an app row, so its hover fill is the same squarish shape.
        var addH: CGFloat = 40
        var h: CGFloat = 40
        // The width buttons at the bottom: stacked in the icons-only strip (and kept that tall while it's
        // expanded, so the rows don't move), side by side otherwise.
        let bs: CGFloat = 28, bGap: CGFloat = 2
        let stacked = iconOnly || expanding
        let nb = CGFloat(sizeButtons.count)
        // Side by side, each row of buttons has a small header over it ("Groups", "Tab Size"). The stacked
        // height reserved while expanded already has room for them.
        let hh = Self.footerHeaderH
        let sizeH = stacked ? nb * bs + (nb - 1) * bGap : bs + hh
        // The group switcher, above the width buttons: stacked like them, or one row (with a line above it).
        let ns = CGFloat(switchButtons.count)
        let switcherH = ns == 0 ? 0 : (stacked ? ns * bs + (ns - 1) * bGap : bs + hh) + 2 * switcherPad
        let footer = sizeH + 8 + switcherH
        // Lots of tabs: rows get shorter rather than running off the bottom (no scrolling for now).
        let avail = y - 8 - addH - gap - footer
        if n > 0, n * (h + gap) > avail { h = max(30, floor(avail / n - gap)) }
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
            let nh: CGFloat = 28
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
        // Headers over the rows of buttons, lined up with the dividers. None in the icons-only strip.
        let headerX = (rowX + 6).rounded(), headerW = max(0, rowW - 12)
        sizeHeader.isHidden = vertical
        groupsHeader.isHidden = vertical || switchButtons.isEmpty
        if !vertical { sizeHeader.frame = NSRect(x: headerX, y: a.minY + 8 + bs + 1, width: headerW, height: hh - 2) }
        // The switcher: above the width buttons as they're laid out now (stacked in the strip), with a line
        // between them.
        sizeDivider.isHidden = switchButtons.isEmpty
        if !switchButtons.isEmpty {
            let sizeTop = a.minY + 8 + (vertical ? k * bs + (k - 1) * bGap : bs + hh)
            let base = sizeTop + switcherPad
            let m = CGFloat(switchButtons.count)
            // A row that doesn't fit gets smaller buttons.
            let sb = vertical ? bs : min(bs, floor((rowW - (m - 1) * bGap) / m))
            let left = vertical ? rowX + (rowW - sb) / 2 : rowX + (rowW - m * sb - (m - 1) * bGap) / 2
            for (i, b) in switchButtons.enumerated() {
                b.frame = vertical
                    ? NSRect(x: left, y: base + (m - 1 - CGFloat(i)) * (sb + bGap), width: sb, height: sb)
                    : NSRect(x: left + CGFloat(i) * (sb + bGap), y: base, width: sb, height: sb)
            }
            if !vertical { groupsHeader.frame = NSRect(x: headerX, y: base + sb + 1, width: headerW, height: hh - 2) }
            let top = vertical ? base + m * (sb + bGap) - bGap : base + sb + hh
            let lw = vertical ? sb - 8 : max(0, rowW - 12)
            let lx = (rowX + (rowW - lw) / 2).rounded()
            let mid = (switcherPad / 2).rounded(.down)
            switcherDivider.frame = NSRect(x: lx, y: top + mid, width: lw, height: 1)
            sizeDivider.frame = NSRect(x: lx, y: sizeTop + mid, width: lw, height: 1)
        }
    }

    private func layoutHorizontal() {
        let h = barHeight - 6
        let y = container.bounds.height - barHeight + 3
        let pad: CGFloat = 5, plusW = barHeight - 8
        let n = CGFloat(max(1, tabViews.count))
        // The group switcher: square buttons after the name, then a short line, then the tabs.
        let ns = CGFloat(switchButtons.count)
        let switcherW = ns == 0 ? 0 : ns * h + (ns - 1) * gap + 13
        func width(nameW: CGFloat) -> CGFloat {
            let start = pad + (nameView == nil ? 0 : nameW + 8) + switcherW
            return min(160, (container.bounds.width - start - plusW - pad - gap * n) / n)
        }
        var nameW = min(180, nameView?.fittingWidth ?? 0)
        if nameField != nil { nameW = max(nameW, 160) }     // room to type while renaming in place
        var w = width(nameW: nameW)
        // Too tight for names: shrink the group name first, then fall back to icon-only tabs.
        let threshold: CGFloat = 96
        if w < threshold, nameView != nil { nameW = min(110, nameW); w = width(nameW: nameW) }
        let iconOnly = w < threshold
        w = max(iconOnly ? 30 : 44, w)

        var x = pad
        if let nameView {
            nameView.frame = NSRect(x: x, y: y, width: nameW, height: h)
            x += nameW + 8
        }
        if !switchButtons.isEmpty {
            for b in switchButtons {
                b.frame = NSRect(x: x, y: y, width: h, height: h)
                x += h + gap
            }
            x += 4 - gap
            switcherDivider.frame = NSRect(x: x, y: y + 8, width: 1, height: h - 16)
            x += 9
        }
        tabsStartX = x
        tabW = w
        for t in tabViews {
            t.iconOnly = iconOnly
            if t !== draggingTab { t.frame = NSRect(x: x, y: y, width: w, height: h) }
            x += w + gap
        }
        plusView?.frame = NSRect(x: x, y: y, width: plusW, height: h)
        if let nameField, let nameView { placeNameField(nameField, over: nameView) }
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
        updatePill()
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
                    if o.tabID == activeTab { highlight.animator().frame = fill(slotFrame(slot)) }
                    slot += 1
                }
            }
        }
        if t.tabID == activeTab { highlight.frame = fill(t.frame) }
    }

    private func dragEnded(_ t: TabView, _ p: NSPoint) {
        dragMoved(t, p)
        draggingTab = nil
        t.alphaValue = 1
        guard let g = group, let id = t.tabID, let tab = g.tab(id) else { return }
        if dragOff {
            Huddle.shared.remove(tab, from: g)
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
            expander.collapse()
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
        }
    }

    // MARK: Positioning

    /// Positions the bar for `windowFrame` (AX coordinates). Normally the bar sits above the window and
    /// reaches `windowCorner` over it to fill its rounded corners; in Auto-Hide (or with no room above) it
    /// floats as a pill over the window's top edge. A sidebar sits beside the window, as tall as it, or
    /// floats over its edge (Auto-Hide, or a split showing).
    func position(for windowFrame: CGRect, _ g: TabGroup) {
        let widthChanged = sideWidth != g.sidebarWidth
        placement = g.placement
        sideWidth = g.sidebarWidth
        lastWindowFrame = windowFrame
        if expanding && (!placement.isSide || sideWidth >= sidebarMinNamed) { expander.collapse() }
        let bf = BarFrame.compute(window: windowFrame, placement: placement, sideWidth: sideWidth, shownWidth: shownWidth,
                                  expanding: expanding, floats: g.autoHides, autoHide: Prefs.autoHide,
                                  visibleTop: placement.isSide ? nil : Screens.visibleAX(for: windowFrame)?.minY)
        let ax = bf.panel, overlay = bf.overlay, radius = bf.radius
        let shown = bf.glassShown, hidden = bf.glassHidden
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
    }

    // MARK: Hover to expand

    // The bar's answers to the expander (weak: a running display link keeps the expander alive).
    private func makeExpander() -> HoverExpander {
        let x = HoverExpander(view: root)
        x.baseWidth = { [weak self] in self?.sideWidth ?? 0 }
        x.canStart = { [weak self] in self?.canExpand ?? false }
        x.pointerOnStrip = { [weak self] in self.map { $0.pointer(in: $0.hoverZone.frame) } ?? false }
        x.pointerOnGlass = { [weak self] in self.map { $0.pointer(in: $0.background.frame.insetBy(dx: -2, dy: -2)) } ?? false }
        x.busy = { [weak self] in self?.expandBusy ?? false }
        x.mustCollapse = { [weak self] in self?.mustCollapse ?? true }
        x.onWidth = { [weak self] in
            guard let self, let f = self.lastWindowFrame, let g = self.group else { return }
            self.position(for: f, g)
        }
        x.onPinButtons = { [weak self] on in self?.tabViews.forEach { $0.buttonsPinned = on } }
        // Titles are only read every 10 s while the strip shows none; get them fresh as it expands.
        return x
    }

    /// An icons-only sidebar that's fully showing, with nothing else going on.
    private var canExpand: Bool {
        guard placement.isSide, sideWidth < sidebarMinNamed, isVisible, revealed, !dragHidden, !occluded,
              alphaValue == 1, background.alphaValue == 1, draggingTab == nil, dropOverlay == nil,
              NSEvent.pressedMouseButtons == 0, lastWindowFrame != nil,
              let g = group, !g.dragging, !g.resizingSidebar else { return false }
        return true
    }
    /// Mid-click, dragging a tab, renaming, or one of its menus open.
    private var expandBusy: Bool {
        NSEvent.pressedMouseButtons != 0 || draggingTab != nil || nameField != nil
            || RunLoop.current.currentMode == .eventTracking
    }
    private var mustCollapse: Bool {
        guard lastWindowFrame != nil, let g = group else { return true }
        return g.dragging || g.resizingSidebar || !isVisible || !revealed || dropOverlay != nil
    }

    private func pointer(in r: NSRect) -> Bool {
        convertToScreen(root.convert(r, to: nil)).contains(NSEvent.mouseLocation)
    }

    /// A click on the strip (picking a tab) starts the expand delay over, so clicking through tabs doesn't
    /// set off the expansion mid-pick. It expands `HoverExpander.delay` after the last click if the pointer stays.
    override func sendEvent(_ event: NSEvent) {
        if placement.isSide, [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type) {
            expander.cancelWait()
        }
        super.sendEvent(event)
        // The delay starts counting again once the button is up (a click's mouse-up; a tab drag's is taken
        // by its own loop, and the next pointer move restarts it instead).
        if !expanding, placement.isSide, [.leftMouseUp, .rightMouseUp, .otherMouseUp].contains(event.type) {
            DispatchQueue.main.async { [weak self] in self?.expander.pointerArrived() }
        }
    }

    /// Slide applies to a bar floating over its window; a docked bar always fades.
    private var slides: Bool { Prefs.revealStyle == .slide && overlayMode }

    // MARK: Visibility
    //
    // Whether a positioned bar shows, and takes clicks, comes from three independent reasons it might not.
    // (With nothing to show at all, it's ordered out instead: `hide`.)
    // - not `revealed`: Auto-Hide with the pointer away. The glass slides out or fades; the hint line stays.
    // - `dragHidden`: its window is being dragged or resized. The whole panel fades.
    // - `occluded`: another window covers the window's edge next to the tabs (see Huddle.updateOcclusion).
    //   Hidden at once, and brought in front of other groups' bars when it comes back.
    // Clicks pass through whenever any of them hides it: a hidden panel still sits over whatever is
    // under it, such as another group's tabs at the same spot.

    private(set) var revealed = true
    private(set) var dragHidden = false
    private(set) var occluded = false

    private func syncMouse() { ignoresMouseEvents = !revealed || dragHidden || occluded }

    /// Ordered in (invisibly) if it was out. Returns true when it was. Call `settleAlpha` once it's on the
    /// right Space.
    func orderInInvisibly() -> Bool {
        guard !isVisible else { return false }
        alphaValue = 0
        orderFrontRegardless()
        return true
    }
    /// The panel's opacity from its state, at once.
    func settleAlpha() { alphaValue = dragHidden ? 0 : 1 }

    func setDragHidden(_ on: Bool, animated: Bool) {
        guard on != dragHidden || alphaValue != (on ? 0 : 1) else { return }
        dragHidden = on
        syncMouse()
        if on { updatePill() }
        guard animated else { settleAlpha(); return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.15
            animator().alphaValue = on ? 0 : 1
        }
    }

    func setOccluded(_ on: Bool) {
        guard on != occluded else { return }
        occluded = on
        if on { expander.collapse() }
        root.isHidden = on
        syncMouse()
        if on { updatePill() }
        if !on, isVisible { orderFrontRegardless() }
    }

    /// Auto-Hide: shows or hides the bar, by sliding its glass in from the window's edge or by fading.
    func setRevealed(_ on: Bool, animated: Bool) {
        revealed = on
        syncMouse()
        if !on { updatePill() }
        updateHint(animated: animated)
        if slides {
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

    /// A bar showing the group's name (the top bar, or a sidebar that isn't icons only): edit it right there. Return saves, Esc cancels, clicking
    /// anywhere else saves. Returns false when there's no name on screen to edit (use the dialog).
    func beginRename() -> Bool {
        guard nameField == nil, let nameView, !nameView.isHidden, isVisible, let g = group else { return false }
        let f = BarTextField(string: g.title ?? "")
        f.placeholderString = "Group name"
        f.font = .systemFont(ofSize: 12, weight: .bold)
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
        if vertical { placeNameField(f, over: nameView) } else { layoutTabs() }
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
        if !vertical { layoutTabs() }                // back to the name's own width
        guard let g = group else { return }
        if save { Huddle.shared.setTitle(g, text) }
        Huddle.shared.focusGroupApp(g)
    }

    func hide() {
        endRename(save: true)
        expander.collapse()
        if isVisible { orderOut(nil) }
        updatePill()
        space = nil
    }
    func invalidate() { layoutKey = nil }
}
