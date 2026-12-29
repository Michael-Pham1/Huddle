import AppKit
import ApplicationServices

extension Huddle {
    // MARK: Switching tabs

    func switchTo(_ g: TabGroup, _ index: Int, activate: Bool) {
        guard !screenLocked, g.tabs.indices.contains(index) else { return }
        let tab = g.tabs[index]
        updateNativeSelection(for: tab)
        guard let index = g.tabs.firstIndex(of: tab) else { return }
        if let pending = g.presentation, pending.tab != g.tabs[index] {
            g.endPresentation()
        }
        if g.opening != nil { g.pendingOpen = nil; g.bar.update(g) }   // a new switch cancels a pending open
        // The other side of the split that's showing is already on screen: only the focus moves.
        if tab != g.activeTab, g.isSplitShowing, let cur = g.activeTab, g.partner(of: cur) == tab,
           let app = Apps.running(tab.bid), !app.isHidden, tab.window != nil {
            focusSide(g, index, app, activate: activate)
            return
        }
        if let app = Apps.running(tab.bid), tab.window != nil {
            show(g, index, app, activate: activate)
        } else {
            open(g, tab, activate: activate)
        }
    }

    /// Focuses the other side of a showing split and moves stacked siblings behind it.
    func focusSide(_ g: TabGroup, _ index: Int, _ app: NSRunningApplication, activate: Bool) {
        let tab = g.tabs[index]
        let sameApp = g.activeTab?.bid == tab.bid
        let needsActivation = activate && !app.isActive
        g.activeTab = tab
        if !sameApp || needsActivation {
            suppressUntil = Date().addingTimeInterval(Timing.focusSettle)
            switchTarget = tab
        }
        g.bar.update(g)
        if activate {
            if let w = tab.window {
                if needsActivation { app.activate() }
                AX.focus(w, pid: app.processIdentifier, frontmost: needsActivation)
            }
        }
        lastFocused[tab.bid] = tab.id
        if let partner = g.partner(of: tab), partner.bid == tab.bid {
            for sibling in g.tabs where sibling.bid == tab.bid && sibling != tab && sibling != partner && !sibling.minimized {
                stack(sibling, behind: tab, in: g)
            }
        }
        refreshAll()
        save()
    }

    /// Shows the tab's window and, if needed, the other side of its split.
    func show(_ g: TabGroup, _ index: Int, _ app: NSRunningApplication, activate: Bool) {
        let previous = g.activeTab
        let tab = g.tabs[index]
        tab.closeAsked = false
        let home = activate ? space(of: g) : nil
        let wasDocked = g.docked
        g.activeTab = tab
        g.revealUntil = Date().addingTimeInterval(Timing.switchFlash)
        suppressUntil = Date().addingTimeInterval(Timing.switchSettle)
        switchTarget = tab
        g.syncedFrame = nil

        // A parked split partner returns with its side when the pair is selected again.
        var shown = [tab]
        if let partner = g.partner(of: tab), partner.window != nil,
           g.available(partner) || partner.wid.map(parked.contains) == true { shown.append(partner) }
        let focus = activate || app.isActive
        let sameApp = previous != tab && previous?.bid == tab.bid && !app.isHidden
            && previous.map { g.onScreen[$0] != nil } == true
        let transition = TabPresentation(tab: tab, previous: previous, focus: focus, activate: activate && !sameApp)
        g.presentation = transition

        if wasDocked && shown.count == 2 { g.holdDock = true }
        g.bar.update(g)
        animateSplitChange(g)
        var hidden: [NSRunningApplication] = []
        var prepared = Set<String>()
        for t in shown {
            guard let a = Apps.running(t.bid), let w = t.window else { continue }
            let firstForApp = prepared.insert(t.bid).inserted
            if firstForApp, let home { bring(t, in: g, app: a, to: home) }
            if a.isHidden {
                if !t.minimized, !setSlot(g, t, w) { splitRefused(g) }
                guard firstForApp else { continue }
                // Window order can't be changed while hidden. Prevent windows in other groups
                // from appearing at all before the shown notification can raise the target.
                transition.awaitingApps.insert(t.bid)
                putAway(t.bid, app: a, beforeUnhide: true, replacing: (g, shown))
                hidden.append(a)
            }
        }
        // unhide() can return false while an asynchronous unhide is already underway.
        for a in hidden { a.unhide() }
        if transition.awaitingApps.isEmpty { place(g, transition) }
    }

    func isAwaitingShow(of bid: String) -> Bool {
        groups.contains { g in
            g.presentation.map { $0.awaitingApps.contains(bid) || ($0.awaitingRestore != nil && $0.tab.bid == bid) } == true
        }
    }

    /// The window a switch is waiting on finished un-minimizing: carry on placing it. Returns whether one was.
    @discardableResult
    func restoreFinished(_ wid: CGWindowID) -> Bool {
        guard let g = groups.first(where: { $0.presentation?.awaitingRestore == wid }), let transition = g.presentation else { return false }
        transition.awaitingRestore = nil
        place(g, transition)
        return true
    }

    /// AppKit restores the old window order on unhide. Change it as soon as AX says the app is shown.
    func applicationShown(_ bid: String) {
        for g in groups {
            guard let transition = g.presentation, transition.awaitingApps.remove(bid) != nil else { continue }
            if transition.tab.bid == bid, let app = Apps.running(bid), !transition.tab.minimized,
               let w = transition.tab.window {
                AX.focus(w, pid: app.processIdentifier, frontmost: false)
            }
            if !transition.isWaiting { place(g, transition) }
        }
    }

    private func cancelPresentation(_ g: TabGroup, _ transition: TabPresentation) {
        guard g.presentation === transition else { return }
        g.endPresentation()
        if let previous = transition.previous, g.tabs.contains(previous) { g.activeTab = previous }
        SplitCurtain.shared.windowsInPlace()
        refreshAll()
    }

    /// Covers a change to or from a split with the curtain's animation (see SplitCurtain). Only when a pair
    /// is involved (before or after), the group is on the Space you're looking at, and something moves.
    func animateSplitChange(_ g: TabGroup) {
        // What was on screen. An app that just quit still counts: its card slides away.
        let before = g.onScreen.filter { Apps.running($0.key.bid).map { !$0.isHidden } ?? true }
        var after: [Tab: CGRect] = [:]
        for t in g.shownTabs { if let r = g.slot(t) { after[t] = r } }
        guard before.count == 2 || after.count == 2, !before.isEmpty, !after.isEmpty,
              space(of: g) == Spaces.active, before != after else { return }
        SplitCurtain.shared.play(before: before, after: after)
    }

    // MARK: Opening an app that isn't open (or has no window)

    /// Keep the active tab in place until this exact tab is bound by the app observer.
    func open(_ g: TabGroup, _ tab: Tab, activate: Bool) {
        let pending = TabOpen(tab: tab, activate: activate)
        g.pendingOpen = pending
        g.bar.update(g)
        let app = Apps.running(tab.bid)
        let launching = app == nil || app?.isFinishedLaunching == false
        if app?.isFinishedLaunching != false { request(tab.bid, visibly: false) }
        // Some apps only create a window when asked to reopen in the foreground.
        after(launching ? Timing.openRetryLaunching : Timing.openRetryRunning) { [weak g, weak pending] in
            guard let g, let pending, g.pendingOpen === pending, !self.screenLocked,
                  self.groups.contains(where: { $0 === g }) else { return }
            // Another saved window may be open while the clicked one is waiting for its title.
            if self.appWatches[tab.bid]?.restore?.windows.isEmpty != false { self.request(tab.bid, visibly: true) }
        }
        startOpenDeadline(tab)
    }

    /// Gives up on the tab's window after a while. A tab added for a new window goes, even if you switched to
    /// another tab meanwhile; any other stays dimmed. Opening it again starts over. While locked, windows can't
    /// be seen, so nothing is given up: unlocking restarts the deadline.
    func startOpenDeadline(_ tab: Tab) {
        tab.openAttempt += 1
        let attempt = tab.openAttempt
        after(Timing.openGiveUp) { [weak tab] in
            guard let tab, tab.openAttempt == attempt, !self.screenLocked, !Self.sessionIsLocked,
                  let g = self.groups.first(where: { $0.tabs.contains(tab) }) else { return }
            if tab.provisional {
                self.removeClosedTabs([tab], activate: false)
            } else if g.opening == tab {
                g.pendingOpen = nil
                g.bar.update(g)
            }
        }
    }

    /// Launches the app, or sends a running one a "reopen" (like clicking its Dock icon).
    private func request(_ bid: String, visibly: Bool) {
        let running = Apps.running(bid)
        guard let url = running?.bundleURL ?? Apps.url(bid) else { return }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = visibly
        cfg.hides = !visibly && running == nil
        NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, _ in }
    }

    @discardableResult
    func completeOpen(in g: TabGroup, tab: Tab, app: NSRunningApplication) -> Bool {
        guard let pending = g.pendingOpen, pending.tab == tab, tab.window != nil,
              let index = g.tabs.firstIndex(of: tab) else { return false }
        g.pendingOpen = nil
        show(g, index, app, activate: pending.activate)
        return true
    }

    /// The Space a group is on: where its current tab's window is, else the Space you're looking at.
    func space(of g: TabGroup) -> UInt64 {
        if let wid = g.activeWID, let s = Spaces.of(Int(wid)) { return s }
        return g.bar.space ?? Spaces.active
    }

    /// If the tab's window is on another Space, moves the app's windows onto the group's Space before
    /// it's shown. Otherwise macOS would jump to that Space. Only done when you switch tabs yourself
    /// (click, ⌘J/⌘K, menus): after a ⌘Tab, macOS has already taken you to the app's Space.
    func bring(_ tab: Tab, in group: TabGroup, app: NSRunningApplication, to space: UInt64) {
        guard !groups.contains(where: { $0 !== group && $0.tab(of: tab.bid) != nil }),
              !freed.values.contains(where: { $0.saved.bid == tab.bid }) else { return }
        let pid = app.processIdentifier
        if let wid = tab.wid, let from = Spaces.of(Int(wid)) {
            if from != space { Spaces.moveApp(pid, to: space) }
        } else {
            let spaces = Spaces.ofApp(pid)
            if !spaces.isEmpty && !spaces.contains(space) { Spaces.moveApp(pid, to: space) }
        }
    }

    private func place(_ g: TabGroup, _ transition: TabPresentation) {
        let tab = transition.tab
        guard g.presentation === transition, g.activeTab == tab,
              let w = tab.window, let app = Apps.running(tab.bid) else { return }
        let wasMinimized = tab.minimized
        let restored = restoreWindow(tab)
        guard restored else {
            cancelPresentation(g, transition)
            return
        }
        if let partner = g.partner(of: tab), partner.wid.map(parked.contains) == true { _ = restoreWindow(partner) }
        // Coming back from the Dock: the previous tab stays until the window lands (see awaitingRestore).
        if wasMinimized, let wid = tab.wid {
            transition.awaitingRestore = wid
            after(Timing.restoreFallback) { if transition.awaitingRestore == wid { self.restoreFinished(wid) } }
            return
        }
        guard let frame = AX.frame(w) else {
            checkFailedFrame(tab)
            cancelPresentation(g, transition)
            return
        }
        if g.frame == nil { g.frame = Screens.roomForBar(frame, g.room) }
        let shown = g.shownTabs
        if !shown.allSatisfy({ t in t.window.map { setSlot(g, t, $0) } == true }) {
            splitRefused(g)
            for t in g.shownTabs { if let tw = t.window { setSlot(g, t, tw) } }
        }
        if transition.focus {
            for t in g.shownTabs where t != tab {
                if let tw = t.window { AX.raise(tw) }
            }
            // Main and raised before the app activates: activation brings the app's main window forward,
            // which can be its window in another group (that one showed instead of the clicked tab's).
            AX.focus(w, pid: app.processIdentifier, frontmost: false)
            lastFocused[tab.bid] = tab.id
        }
        if transition.activate {
            app.activate()
            AXUIElementSetAttributeValue(AXUIElementCreateApplication(app.processIdentifier),
                                         kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        }
        hideOthers(g, transition)
    }

    private func restoreWindow(_ tab: Tab) -> Bool {
        guard tab.minimized else { return true }
        guard Apps.running(tab.bid)?.isHidden == false, let window = tab.window,
              AX.setMinimized(window, false) else { return false }
        if let wid = tab.wid { parked.remove(wid) }
        tab.minimized = false
        return true
    }

    private func hideOthers(_ g: TabGroup, _ transition: TabPresentation) {
        // Give the replacement a frame to draw before the old window closes or its app hides.
        after(Timing.hideOthersDelay) {
            guard !self.screenLocked, g.presentation === transition, g.activeTab == transition.tab else { return }
            let shown = Set(g.shownTabs)
            for other in g.tabs where !shown.contains(other) {
                self.whenCovered.removeValue(forKey: other)?()
            }
            var bids = Set(g.bids)
            if let previous = transition.previous { bids.insert(previous.bid) }
            for bid in bids {
                if let app = Apps.running(bid) { self.putAway(bid, app: app) }
            }
            g.endPresentation()
            SplitCurtain.shared.windowsInPlace()
            self.refreshAll()
            self.save()
        }
    }

    func putAway(_ bid: String, app: NSRunningApplication, beforeUnhide: Bool = false,
                 replacing: (group: TabGroup, tabs: [Tab])? = nil) {
        guard !screenLocked else { return }
        let entries = tabs(of: bid)
        guard !entries.isEmpty else { return }
        if beforeUnhide, entries.contains(where: { $0.tab.wid != nil && $0.tab.window == nil }) {
            // Hidden apps expose windows from other Spaces, including ones AX couldn't bind at startup.
            reconnectKnownWindows(app, bid: bid)
        }
        var visible: [UUID: [Tab]] = [:]
        for g in groups {
            let selected = replacing.flatMap { $0.group === g ? $0.tabs : nil } ?? g.tabsKeepingAppsVisible
            let shown = selected.filter { $0.bid == bid }
            if !shown.isEmpty { visible[g.id] = shown }
        }
        let showsFreed = freed.values.contains { $0.saved.bid == bid && !$0.minimized }
        for (g, t) in entries {
            let local = visible[g.id] ?? []
            guard !local.contains(t) else { continue }
            switch WindowTabs.putAway(showsSibling: !local.isEmpty, showsOtherGroup: !visible.isEmpty,
                                      showsFreedWindow: showsFreed || beforeUnhide) {
            case .hideApp:
                if !app.isHidden { app.hide() }
                return
            case .stack:
                if !beforeUnhide, !t.minimized, let shown = g.shownTab(of: bid, among: local) {
                    stack(t, behind: shown, in: g)
                }
            case .minimize:
                if !t.minimized, let w = t.window, let wid = t.wid, AX.setMinimized(w, true) {
                    parked.insert(wid)
                    t.minimized = true
                }
            }
        }
    }

    func stack(_ tab: Tab, behind shown: Tab, in g: TabGroup) {
        guard let w = tab.window, let slot = g.slot(shown), AX.frame(w) != slot else { return }
        AX.setFrame(w, slot)
    }

    // MARK: Tab actions

    /// Runs `action` on a tab's app. If it's the tab you're on, the nearest tab is shown first.
    func whenSwitchedAway(from tab: Tab, in g: TabGroup, excluding: Set<Tab> = [],
                          activate: Bool = true, _ action: @escaping () -> Void) {
        guard g.tabs.contains(tab) else { return }
        // The other side grows to full size first, then the action runs behind it.
        if let p = g.partner(of: tab) {
            let shownSide = g.isSplitShowing
            g.endSplit()
            if shownSide, !excluding.contains(p), let pi = g.tabs.firstIndex(of: p) {
                whenCovered[tab] = action
                switchTo(g, pi, activate: activate)
                after(Timing.coveredFallback) { self.whenCovered.removeValue(forKey: tab)?() }
                return
            }
        }
        guard g.activeTab == tab, let i = g.tabs.firstIndex(of: tab), let next = nextAfterClosing(g, i, excluding: excluding) else {
            action()
            return
        }
        whenCovered[tab] = action
        switchTo(g, next, activate: activate)
        // If the switch never completes (the other app never shows a window), do it anyway.
        after(Timing.coveredFallback) { self.whenCovered.removeValue(forKey: tab)?() }
    }

    /// Closes the tab's window, like its red button. A window with native tabs closes as a whole
    /// (owner's call, 2026-12-16): AppKit's close button closes only the selected native tab and
    /// selects the next, which the Huddle tab follows, so this keeps closing until none is left.
    func closeWindow(_ tab: Tab, in g: TabGroup) {
        updateNativeSelection(for: tab)
        guard g.tabs.contains(tab), let w = tab.window,
              AX.element(w, kAXCloseButtonAttribute) != nil else { NSSound.beep(); return }
        whenSwitchedAway(from: tab, in: g) {
            var closed = Set<CGWindowID>()
            while let selected = tab.window, let wid = tab.wid, closed.insert(wid).inserted {
                let set = AX.nativeTabSet(selected)
                if let set { self.appWatches[tab.bid]?.nativeTabs[wid] = set }
                guard AX.close(selected) else { return }
                tab.closeAsked = true
                guard set != nil, let watch = self.appWatches[tab.bid], let app = Apps.running(tab.bid) else { break }
                self.reconcileNativeTabs(watch, app: app)
            }
            // A retained AppKit window can lose its AX element immediately but keep its server ID
            // during the close animation. A successful press and an invalid element confirm this close.
            if let selected = tab.window, AX.isInvalidWindow(selected),
               let wid = tab.wid, self.appWatches[tab.bid]?.nativeTabs[wid] == nil {
                self.removeClosedTabs([tab], activate: false)
            } else {
                self.checkClosedWindows([tab], verifyAX: [tab])
            }
        }
    }

    /// Quits the tab's app (like ⌘Q).
    func quit(_ tab: Tab, in g: TabGroup) {
        guard let app = Apps.running(tab.bid) else { return }
        let affected = groups.compactMap { group in
            group.shownTabs.first { $0.bid == tab.bid }.map { (group, $0) }
        }
        if affected.isEmpty { app.terminate(); return }
        var remaining = affected.count
        for (group, shown) in affected {
            whenSwitchedAway(from: shown, in: group, excluding: Set(group.tabs.filter { $0.bid == tab.bid }),
                             activate: group === g && app.isActive) {
                remaining -= 1
                if remaining == 0 { app.terminate() }
            }
        }
    }

    /// Goes to a group: its current tab, on its own Space.
    func goTo(_ g: TabGroup) {
        lastGroup = g.id
        switchTo(g, g.activeIndex, activate: true)
    }

    /// ⌘⇧J / ⌘⇧K: the previous or next group, in the menu's order. From an app outside every group, the
    /// first press goes back to the group you used last.
    func cycleGroup(_ step: Int) {
        let groups = nonemptyGroups
        guard trusted, !groups.isEmpty else { return }
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        if let cur = front.flatMap({ focusedGroup(of: $0) }), let i = groups.firstIndex(where: { $0 === cur }) {
            goTo(groups[WindowTabs.step(from: i, by: step, count: groups.count)])
        } else {
            goTo(groups.first { $0.id == lastGroup } ?? groups[0])
        }
    }

    func cycle(_ step: Int) {
        guard let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
              let g = focusedGroup(of: front), g.tabs.count > 1 else { return }
        // A tab that's still opening isn't the active one yet. Stepping from it lets the keys get past it.
        let from = g.opening.flatMap(g.tabs.firstIndex) ?? g.activeIndex
        switchTo(g, WindowTabs.step(from: from, by: step, count: g.tabs.count), activate: true)
    }
}
