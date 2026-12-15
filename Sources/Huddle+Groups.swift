import AppKit
import QuartzCore
import ApplicationServices
import Carbon.HIToolbox
import ServiceManagement
import UniformTypeIdentifiers

extension Huddle {
    // MARK: Group editing

    func group(containing bid: String) -> TabGroup? { groups.first { $0.members.contains(bid) } }

    /// The group's icon in every bar's switcher (nil = its name's first letter).
    func setSymbol(_ g: TabGroup, _ symbol: String?) {
        g.symbol = symbol
        save()
        for x in groups { x.bar.update(x) }
    }

    /// Applies the New Group / Edit Group window.
    func applyEditor(group g: TabGroup?, members bids: [String], title: String?, symbol: String?, anchor: String?) {
        guard bids.count >= 2 else { return }
        defer { for x in groups { x.bar.update(x) } }     // every bar's switcher shows every group
        if let g {
            g.symbol = symbol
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
            g.symbol = symbol
            if let a = Apps.running(anchorBid), let w = AX.mainWindow(pid: a.processIdentifier), let f = AX.frame(w) {
                g.frame = Screens.roomForBar(f, g.room)
                AX.setFrame(w, g.frame!)
            }
            groups.append(g)
            switchTo(g, g.active, activate: true)
        }
        save()
        after(Timing.resyncHiddenAfterCreate) { self.syncHiddenFrames() }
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
        save()
        refreshAll()
        after(Timing.resyncHidden) { self.syncHiddenFrames() }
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
        save()
        refreshAll()
        after(Timing.resyncHidden) { self.syncHiddenFrames() }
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

    @objc func backgroundColorPicked(_ p: NSColorPanel) {
        Prefs.backgroundHex = p.color.hexString
        Prefs.background = .color
        applyBackground()
    }

    func applyBarSettings(autoHideWas: Bool? = nil) {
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
            g.bar.setRevealed(!g.autoHides, animated: false)
        }
        updateFastTimer()
        refreshAll()
        after(Timing.resyncHidden) { self.syncHiddenFrames() }
    }
}
