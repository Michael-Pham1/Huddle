import AppKit
import QuartzCore
import ApplicationServices
import Carbon.HIToolbox
import ServiceManagement
import UniformTypeIdentifiers

extension Huddle {
    // MARK: Split view

    /// Why two apps can't sit side by side in the group's frame (their minimum widths add up to more
    /// than it), or nil if they fit.
    func splitProblem(_ g: TabGroup, _ a: String, _ b: String) -> String? {
        guard let width = g.pairArea?.width, MinWidths.of(a) + MinWidths.of(b) > width else { return nil }
        return "\(Apps.name(a)) and \(Apps.name(b)) don't fit side by side"
    }

    /// Widens the group's frame, within its screen, so both sides of the split fit at their minimum
    /// widths. `keepRight` keeps the right edge where it is (the left edge was dragged), else the left.
    func widenForPair(_ g: TabGroup, keepRight: Bool) {
        guard let s = g.split, var f = g.pairArea, let v = Screens.visibleAX(for: f) else { return }
        let need = Geometry.splitMinimum(MinWidths.of(s.left)) + Geometry.splitMinimum(MinWidths.of(s.right))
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
        return Geometry.clampedRatio(s.ratio, width: w, minLeft: MinWidths.of(s.left), minRight: MinWidths.of(s.right))
    }

    /// Puts a member's window in its slot. For a side of the split, reads back the width the app
    /// accepted: if it's wider, that's the app's minimum width, which is saved. Returns false then.
    @discardableResult
    func setSlot(_ g: TabGroup, _ bid: String, _ w: AXUIElement) -> Bool {
        guard let s = g.slot(bid) else { return true }
        if AX.frame(w) != s { AX.setFrame(w, s) }
        guard g.split?.contains(bid) == true, let got = AX.frame(w), got.width > s.width + 1 else { return true }
        MinWidths.set(bid, got.width)
        return false
    }

    /// A side turned out wider than its slot (its minimum width was just learned): move the divider so
    /// both fit, or end the split if they can't.
    func splitRefused(_ g: TabGroup) {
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
    func splitChanged(_ g: TabGroup, reshow: Bool) {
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
    func addSplitItems(_ m: NSMenu, _ g: TabGroup, for bid: String) {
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

    func detach(_ bid: String) {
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
        for x in groups { x.bar.update(x) }      // drop it from the other bars' switchers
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
        // A bar showing the name edits it in place; otherwise (icons-only strip, or no name yet) a dialog.
        if g.bar.beginRename() { return }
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
}
