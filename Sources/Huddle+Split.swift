import AppKit
import QuartzCore
import ApplicationServices
import Carbon.HIToolbox
import ServiceManagement
import UniformTypeIdentifiers

extension Huddle {
    // MARK: Split view

    /// Why two tabs can't sit side by side in the group's frame (their minimum widths add up to more
    /// than it), or nil if they fit.
    func splitProblem(_ g: TabGroup, _ a: Tab, _ b: Tab) -> String? {
        guard let width = g.pairArea?.width,
              Geometry.splitMinimum(MinWidths.of(a.bid)) + Geometry.splitMinimum(MinWidths.of(b.bid)) > width else { return nil }
        return "\(splitLabel(a, in: g)) and \(splitLabel(b, in: g)) don't fit side by side"
    }

    private func splitLabel(_ tab: Tab, in g: TabGroup) -> String {
        if let i = g.tabs.firstIndex(of: tab), g.appPositions[i].count > 1, let title = tab.shownTitle { return title }
        return Apps.name(tab.bid)
    }

    /// Widens the group's frame, within its screen, so both sides of the split fit at their minimum
    /// widths. `keepRight` keeps the right edge where it is (the left edge was dragged), else the left.
    func widenForPair(_ g: TabGroup, keepRight: Bool) {
        guard let s = g.split, var f = g.pairArea, let v = Screens.visibleAX(for: f) else { return }
        let need = Geometry.splitMinimum(MinWidths.of(s.left.bid)) + Geometry.splitMinimum(MinWidths.of(s.right.bid))
        guard f.width < need, need <= v.width else { return }
        if keepRight { f.origin.x = f.maxX - need }
        f.size.width = need
        if f.minX < v.minX { f.origin.x = v.minX }
        if f.maxX > v.maxX { f.origin.x = v.maxX - need }
        g.frame = g.frame(forPairArea: f)
    }

    /// Keeps the divider where neither side is narrower than its app allows.
    func clampedRatio(_ g: TabGroup, _ s: Split) -> CGFloat {
        guard let w = g.pairArea?.width else { return s.ratio }
        return Geometry.clampedRatio(s.ratio, width: w, minLeft: MinWidths.of(s.left.bid), minRight: MinWidths.of(s.right.bid))
    }

    /// Puts a tab's window in its slot. For a side of the split, reads back the width the app
    /// accepted: if it's wider, that's the app's minimum width, which is saved. Returns false then.
    @discardableResult
    func setSlot(_ g: TabGroup, _ t: Tab, _ w: AXUIElement) -> Bool {
        guard let s = g.slot(t) else { return true }
        if AX.frame(w) != s { AX.setFrame(w, s) }
        guard g.split?.contains(t) == true, let got = AX.frame(w), got.width > s.width + 1 else { return true }
        MinWidths.set(t.bid, got.width)
        return false
    }

    /// A side turned out wider than its slot (its minimum width was just learned): move the divider so
    /// both fit, or end the split if they can't.
    func splitRefused(_ g: TabGroup) {
        guard let s = g.split else { return }
        widenForPair(g, keepRight: false)
        if let why = splitProblem(g, s.left, s.right) {
            NSLog("Huddle: \(why); ending the split")
            // Same notice as a refused ⌥-click, on the side that didn't fit: the one you clicked, unless that's
            // the side that stays (the focused one), then its partner.
            let kept = [g.activeTab, switchTarget].compactMap { $0 }.first { s.contains($0) }
            g.bar.refuseSplit(why, tab: (kept == s.left ? s.right : s.left).id)
            g.split = nil
        } else {
            let r = clampedRatio(g, s)
            g.split?.ratio = r   // not in one statement: see reconcile
        }
        g.syncedFrame = nil
        save()
    }

    /// Shows `other` next to `keep`. If `keep` is already a side of the split, `other` replaces its
    /// partner on the same side; otherwise `other` goes on the right. Any earlier split ends.
    func startSplit(_ g: TabGroup, keep: Tab, with other: Tab) {
        guard keep != other, g.tabs.contains(keep), g.tabs.contains(other) else { return }
        if let why = splitProblem(g, keep, other) { NSLog("Huddle: \(why)"); g.bar.refuseSplit(why, tab: other.id); return }
        let old = g.split
        let focused = g.activeTab
        let wasShowing = g.isSplitShowing
        g.tabs.removeAll { $0 == other }
        let k = g.tabs.firstIndex(of: keep)!
        var s: Split
        if let old, old.right == keep {
            g.tabs.insert(other, at: k)
            s = Split(left: other, right: keep, ratio: old.ratio)
        } else {
            g.tabs.insert(other, at: k + 1)
            s = Split(left: keep, right: other, ratio: old?.left == keep ? old!.ratio : 0.5)
        }
        s.ratio = clampedRatio(g, s)
        g.split = s
        if let focused, let i = g.tabs.firstIndex(of: focused) { g.active = i }
        splitChanged(g, reshow: wasShowing || g.isSplitShowing)
    }

    func swapSides(_ g: TabGroup) {
        guard let s = g.split, let li = g.tabs.firstIndex(of: s.left), let ri = g.tabs.firstIndex(of: s.right) else { return }
        let focused = g.activeTab
        g.tabs.swapAt(li, ri)
        var n = Split(left: s.right, right: s.left, ratio: 1 - s.ratio)   // each app keeps its width
        n.ratio = clampedRatio(g, n)
        g.split = n
        if let focused, let i = g.tabs.firstIndex(of: focused) { g.active = i }
        splitChanged(g, reshow: g.isSplitShowing)
    }

    func unsplit(_ g: TabGroup) {
        guard g.split != nil else { return }
        let wasShowing = g.isSplitShowing
        g.split = nil
        splitChanged(g, reshow: wasShowing)
    }

    /// After the split changed: if it's (or was) on screen, put the windows where they now belong.
    func splitChanged(_ g: TabGroup, reshow: Bool) {
        g.syncedFrame = nil
        save()
        if reshow { switchTo(g, g.active, activate: true) } else { refreshAll() }
    }

    /// ⌥-click on a tab: show it next to the tab you're on. With a split showing, it replaces the side
    /// you're not focused on.
    func optionClick(_ tab: Tab, in g: TabGroup) {
        guard let front = g.activeTab, tab != front, let i = g.tabs.firstIndex(of: tab) else { return }
        if g.split?.contains(tab) == true { switchTo(g, i, activate: true); return }
        startSplit(g, keep: front, with: tab)
    }

    /// The split items for a tab's menu (also used by the menu bar's group menu).
    func addSplitItems(_ m: NSMenu, _ g: TabGroup, for tab: Tab) {
        if let s = g.split, s.contains(tab) {
            m.addItem(ActionItem("Swap Sides") { [weak g] in if let g { Huddle.shared.swapSides(g) } })
            m.addItem(ActionItem("Unsplit \(splitLabel(s.left, in: g)) and \(splitLabel(s.right, in: g))") { [weak g] in
                if let g { Huddle.shared.unsplit(g) }
            })
        } else if let keep = g.activeTab, keep != tab {
            // Another tab: put it beside the one you're on.
            let title = "Split View with \(splitLabel(keep, in: g))"
            if let why = splitProblem(g, keep, tab) {
                m.addItem(disabledItem(title))
                m.addItem(disabledItem(why))
            } else {
                m.addItem(ActionItem(title) { [weak g] in if let g { Huddle.shared.startSplit(g, keep: keep, with: tab) } })
            }
        } else if g.tabs.count > 1 {
            // The tab you're on: pick what goes beside it.
            let sub = NSMenu()
            for other in g.tabs where other != tab {
                let title = splitLabel(other, in: g)
                let item: NSMenuItem
                if splitProblem(g, tab, other) != nil {
                    item = disabledItem("\(title) — doesn't fit")
                    item.image = Apps.icon(other.bid)
                } else {
                    item = ActionItem(title, image: Apps.icon(other.bid)) { [weak g] in
                        if let g { Huddle.shared.startSplit(g, keep: tab, with: other) }
                    }
                }
                sub.addItem(item)
            }
            m.addItem(submenuItem("Split View with", sub))
        }
    }

    func dissolve(_ g: TabGroup) {
        let released = g.tabs.map { ($0, recordRelease($0)) }
        g.bar.hide()
        for tab in g.tabs {
            appWatches[tab.bid]?.forget(tab)
            if let wid = tab.wid { parked.remove(wid) }
        }
        groups.removeAll { $0 === g }
        for (tab, wasParked) in released { revealReleased(tab, wasParked: wasParked) }
        stopWatchingUnusedApps()
        for x in groups { x.bar.update(x) }      // drop it from the other bars' switchers
        saveFreedWindows()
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
        guard let app = Apps.running(g.activeTab?.bid) else { return }
        app.activate()
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(app.processIdentifier),
                                     kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    }

    func rename(_ g: TabGroup) {
        // A bar showing the name edits it in place; otherwise (icons-only strip, or no name yet) a dialog.
        if g.bar.beginRename() { return }
        let alert = NSAlert()
        alert.messageText = "Rename group"
        alert.informativeText = g.bids.map(Apps.name).joined(separator: ", ")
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
        if let app = Apps.running(g.activeTab?.bid) {
            app.activate()
            AXUIElementSetAttributeValue(AXUIElementCreateApplication(app.processIdentifier),
                                         kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        }
        refreshAll()
    }
}
