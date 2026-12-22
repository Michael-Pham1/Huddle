import AppKit
import ApplicationServices

extension Huddle {
    func tabs(of bid: String) -> [(group: TabGroup, tab: Tab)] {
        groups.flatMap { g in g.tabs.filter { $0.bid == bid }.map { (g, $0) } }
    }

    @discardableResult
    func observeApp(_ app: NSRunningApplication, bid: String) -> AppWatch? {
        guard trusted else { return nil }
        if let watch = appWatches[bid] {
            if watch.pid == app.processIdentifier, watch.launchDate == app.launchDate { return watch }
            // A second process of an app that's still running isn't the app relaunching. Clicking a Discord
            // notification starts one that hands over to the first and quits within a second. Watching it
            // made its quitting look like Discord's, which removed the tab.
            if watch.pid != app.processIdentifier,
               NSRunningApplication(processIdentifier: watch.pid)?.isTerminated == false { return nil }
        }
        let watch = AppWatch(bid: bid, pid: app.processIdentifier, launchDate: app.launchDate)
        appWatches[bid] = watch
        return watch
    }

    func stopWatchingUnusedApps() {
        let members = groupedBids
        let freedApps = Set(freed.values.map { $0.saved.bid })
        for bid in appWatches.keys where !members.contains(bid) && !freedApps.contains(bid) {
            appWatches[bid] = nil
            lastFocused[bid] = nil
        }
    }

    func bindWindow(_ window: AXUIElement, wid: CGWindowID, to tab: Tab, watch: AppWatch?) {
        if let old = tab.window, CFEqual(old, window) { return }
        let wasMoving = watch?.forget(tab) == true
        tab.window = window
        tab.wid = wid
        tab.provisional = false
        let app = watch == nil ? Apps.running(tab.bid) : nil
        tab.pid = watch?.pid ?? app?.processIdentifier
        tab.launchDate = watch?.launchDate ?? app?.launchDate
        tab.title = AX.string(window, kAXTitleAttribute)
        tab.minimized = AX.bool(window, kAXMinimizedAttribute)
        tab.missingFrame = false
        watch?.observe(tab, window: window)
        if wasMoving { watch?.setMoving(true, window: window) }
    }

    func appWatch(_ watch: AppWatch, element: AXUIElement, note: String) {
        guard trusted, !screenLocked, appWatches[watch.bid] === watch, let app = Apps.running(watch.bid),
              app.processIdentifier == watch.pid else { return }
        switch note {
        case kAXApplicationShownNotification:
            if isAwaitingShow(of: watch.bid) { applicationShown(watch.bid) } else {
                followShownApp(app, watch: watch)
                refreshAll()
            }
        case kAXWindowCreatedNotification:
            queueNewWindow(element, watch: watch)
        case kAXTitleChangedNotification where restoreTitleChanged(element, watch: watch, app: app):
            break
        case kAXFocusedWindowChangedNotification:
            if !isAwaitingShow(of: watch.bid) { appFocusChanged(app, watch: watch, activated: false) }
        case kAXMainWindowChangedNotification:
            // A native selection can change the main window while the app has no keyboard focus.
            if !isAwaitingShow(of: watch.bid), let id = AX.windowID(element),
               tab(for: id) == nil && freed[id] == nil || (!watch.nativeTabs.isEmpty && watch.nativeTabs[id] == nil) {
                appFocusChanged(app, watch: watch, activated: false, window: element)
            }
        default:
            if let wid = watch.freedID(for: element) {
                freedWindowChanged(wid, note: note, app: app, bid: watch.bid)
                return
            }
            // Destroyed elements can't answer AX queries. Resolve the registration, then verify it is still current.
            guard let tab = watch.tab(for: element), let wid = tab.wid,
                  let entry = self.tab(for: wid), entry.tab === tab,
                  let window = tab.window, CFEqual(window, element) else { return }
            let g = entry.group
            switch note {
            case kAXUIElementDestroyedNotification:
                checkClosedWindows([tab], verifyAX: [tab], activate: app.isActive)
            case kAXWindowMiniaturizedNotification:
                // TextEdit sends a stray miniaturized event just before deminiaturized while coming back.
                guard !parked.contains(wid), !groups.contains(where: { $0.presentation?.awaitingRestore == wid }),
                      AX.copy(window, kAXMinimizedAttribute) as? Bool != false else { return }
                minimize(tab, in: g, activate: app.isActive)
            case kAXWindowDeminiaturizedNotification:
                if restoreFinished(wid) { return }
                if parked.contains(wid), AX.copy(window, kAXMinimizedAttribute) as? Bool == true { return }
                parked.remove(wid)
                tab.minimized = false
                if app.isActive { appFocusChanged(app, watch: watch, activated: false) }
                refreshAll()
            case kAXTitleChangedNotification:
                let prior = tab.shownTitle
                let title = AX.string(window, kAXTitleAttribute)
                if title != tab.title { tab.title = title }
                if tab.shownTitle != prior { g.bar.update(g) }
            case kAXMovedNotification, kAXResizedNotification:
                if note == kAXMovedNotification, let set = watch.nativeTabs[wid], NSEvent.pressedMouseButtons == 0,
                   AX.element(set.bar, kAXWindowAttribute).flatMap(AX.windowID) != wid {
                    reconcileNativeTabs(watch, app: app)
                    guard tab.wid == wid, self.tab(for: wid)?.tab === tab else { return }
                }
                if g.onScreen[tab] != nil { windowChanged(g, tab) }
            default: break
            }
        }
    }

    func appFocusChanged(_ app: NSRunningApplication, watch: AppWatch, activated: Bool, window main: AXUIElement? = nil) {
        let window = main ?? AX.element(watch.application, kAXFocusedWindowAttribute)
        let wid = window.flatMap(AX.windowID)
        let rebound: Set<CGWindowID>
        if let wid, watch.nativeTabs[wid] == nil,
           !watch.nativeTabs.isEmpty || (tab(for: wid) == nil && freed[wid] == nil) {
            rebound = reconcileNativeTabs(watch, app: app)
        } else {
            rebound = []
        }
        let entries = tabs(of: watch.bid)
        let previous = entries.compactMap { $0.group.activeTab == $0.tab && $0.tab.wid != wid ? $0.tab : nil }
        let active = app.isActive
        checkClosedWindows(entries.map(\.tab), verifyAX: previous, freedIDs: freed.values.compactMap {
            $0.saved.bid == watch.bid ? $0.saved.wid : nil
        }, activate: active, checkNative: false)
        guard appWatches[watch.bid] === watch, !app.isHidden, let window else { return }
        if let wid, rebound.contains(wid) { return }
        if let wid, freed[wid] != nil {
            bindFreedWindow(window, wid: wid, watch: watch)
        } else if let wid, let entry = tab(for: wid) {
            guard entry.tab.bid == watch.bid,
                  entry.tab.window != nil || entry.tab.saved.matches(pid: watch.pid, launchDate: watch.launchDate) else { return }
            bindWindow(window, wid: wid, to: entry.tab, watch: watch)
            // Parking a window can make its app focus a sibling even while another app is in front.
            if !completeOpen(in: entry.group, tab: entry.tab, app: app), activated || app.isActive {
                followFocus(entry.tab, in: entry.group, app: app, activated: activated)
            }
        } else {
            // Discord reports focus before window-created. Both events share this one delayed check.
            queueNewWindow(window, watch: watch, wid: wid)
        }
    }

    func queueNewWindow(_ window: AXUIElement, watch: AppWatch, wid: CGWindowID? = nil) {
        if let id = wid ?? AX.windowID(window), tab(for: id)?.tab.window != nil || freed[id] != nil { return }
        guard groupedBids.contains(watch.bid) || freed.values.contains(where: { $0.saved.bid == watch.bid }) else { return }
        guard watch.pendingWindows.insert(window).inserted else { return }
        after(Timing.newWindowSettle) { [weak watch] in
            guard let watch, self.appWatches[watch.bid] === watch else { return }
            watch.pendingWindows.remove(window)
            guard let id = wid ?? AX.windowID(window) else { return }
            self.addNewWindow(window, wid: id, watch: watch)
        }
    }

    private func addNewWindow(_ window: AXUIElement, wid: CGWindowID, watch: AppWatch) {
        let bid = watch.bid
        guard trusted, !screenLocked, freed[wid] == nil,
              let app = Apps.running(bid), app.processIdentifier == watch.pid else { return }
        let (windows, error) = AX.elementList(watch.application, kAXWindowsAttribute)
        if error == .success, !windows.isEmpty {
            reconcileNativeTabs(watch, app: app, elements: windows)
            // A created element remains callable even after it becomes a background native tab.
            // A primary-window fallback still covers Catalyst and ordinary off-Space windows.
            guard windows.contains(window) || AX.primaryWindowAttributes.contains(where: {
                AX.element(watch.application, $0).map { CFEqual($0, window) } == true
            }) else { return }
        }
        guard freed[wid] == nil else { return }
        if let entry = tab(for: wid) {
            guard entry.tab.window == nil, entry.tab.bid == bid,
                  entry.tab.saved.matches(pid: watch.pid, launchDate: watch.launchDate) else { return }
            if !collectRestoreWindow(window, wid: wid, watch: watch, app: app) {
                bindWindow(window, wid: wid, to: entry.tab, watch: watch)
                _ = completeOpen(in: entry.group, tab: entry.tab, app: app)
                refreshAll()
            }
            return
        }
        guard let destination = groupForNewWindow(bid), AX.acceptsTab(window, hidden: app.isHidden) else { return }
        if collectRestoreWindow(window, wid: wid, watch: watch, app: app) { return }
        let focused = AX.element(watch.application, kAXFocusedWindowAttribute).map { CFEqual($0, window) } == true
        // A running app may have kept one waiting tab at the grace deadline.
        let unbound = tabs(of: bid).filter { $0.tab.wid == nil }
        let waiting = unbound.first { $0.group.opening == $0.tab } ?? unbound.first
        let g = waiting?.group ?? destination
        let tab = waiting?.tab ?? insertWindowTab(bid, in: g)
        // You switched to another tab while this one's window was opening: it joins without being shown.
        let movedOn = tab.provisional && g.opening != tab && g.activeTab != tab && !app.isActive
        bindWindow(window, wid: wid, to: tab, watch: watch)
        if !completeOpen(in: g, tab: tab, app: app) {
            if focused, !movedOn, !app.isHidden, Date() > suppressUntil {
                followFocus(tab, in: g, app: app, activated: false, newWindow: true)
            } else {
                putAway(bid, app: app)
                // An app may order a background window in front without giving it keyboard focus.
                if !focused, !app.isHidden, let sibling = g.shownTab(of: bid, among: g.shownTabs),
                   let shown = sibling.window {
                    AX.raise(shown)
                }
            }
        }
        g.syncedFrame = nil
        refreshAll()
        save()
    }

    func insertWindowTab(_ bid: String, in g: TabGroup) -> Tab {
        let tab = Tab(bid: bid)
        g.tabs.insert(tab, at: WindowTabs.insertionIndex(for: bid, in: g.tabs.map(\.bid)))
        return tab
    }

    func groupForNewWindow(_ bid: String) -> TabGroup? {
        let candidates = groups.filter { $0.tab(of: bid) != nil }
        let last = lastFocused[bid].flatMap { id in candidates.first { $0.tab(id) != nil } }
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let frontGroup = front == bid ? lastGroup : front.flatMap { focusedGroup(of: $0)?.id }
        let id = WindowTabs.destination(in: candidates.map(\.id), lastFocused: last?.id, front: frontGroup)
        return candidates.first { $0.id == id }
    }

    func focusedGroup(of bid: String) -> TabGroup? {
        if let id = lastFocused[bid], let g = groups.first(where: { $0.tab(id) != nil }) { return g }
        return groups.first { $0.tab(of: bid) != nil }
    }

    private func followFocus(_ tab: Tab, in g: TabGroup, app: NSRunningApplication, activated: Bool, newWindow: Bool = false) {
        guard g.opening == nil, !tab.minimized, let i = g.tabs.firstIndex(of: tab) else { return }
        if g.presentation != nil { return }
        let sameAppSide = g.activeTab?.bid == tab.bid && g.partner(of: tab) == g.activeTab
            && g.onScreen[tab] != nil && g.isSplitShowing
        if Date() < suppressUntil, !sameAppSide {
            guard activated else { return }
            if let target = switchTarget, g.tabs.contains(target) { return }
        }
        lastFocused[tab.bid] = tab.id
        if app.isActive { lastGroup = g.id }
        if tab != g.activeTab {
            switchTo(g, i, activate: false)
        } else if activated || newWindow {
            let shown = g.shownTabs
            let shownBids = Set(shown.map(\.bid))
            let othersVisible = g.tabs.contains { !shownBids.contains($0.bid) && !$0.minimized && Apps.running($0.bid)?.isHidden == false }
            if othersVisible || g.slot(tab).map({ tab.window.flatMap(AX.frame) != $0 }) == true || newWindow {
                show(g, i, app, activate: false)
            } else if g.isSplitShowing, !shown.contains(where: { $0.bid == lastFront }),
                      let p = g.partner(of: tab), let w = p.window {
                AX.raise(w)
                after(Timing.raisePartnerDelay) { if !app.isActive, g.activeTab == tab { app.activate() } }
            }
        }
    }

    /// Window IDs survive hiding, minimizing and Space changes. An AX element can disappear
    /// independently, so only use AX to confirm a retained off-screen AppKit window on this Space.
    private func retainedCloseWatch(wid: CGWindowID, bid: String, window: AXUIElement?, minimized: Bool) -> AppWatch? {
        guard !minimized, let window, let app = Apps.running(bid), !app.isHidden,
              let watch = appWatches[bid], AX.isInvalidWindow(window),
              WindowTabs.canVerifyRetainedClose(hidden: false, minimized: false,
                                               space: Spaces.of(Int(wid)), activeSpace: Spaces.active) else { return nil }
        return watch
    }

    private func currentWindow(_ wid: CGWindowID, watch: AppWatch) -> AXUIElement? {
        AX.primaryWindowAttributes.lazy
            .compactMap { AX.element(watch.application, $0) }.first { AX.windowID($0) == wid }
            ?? AX.elements(watch.application, kAXWindowsAttribute).first { AX.windowID($0) == wid }
    }

    /// Tracked windows that left the screen (see WindowEvents): closed, hidden, minimized or behind a native tab.
    /// Only a closed one is destroyed or has an invalid AX element, so the others stop here.
    func windowsLeftScreen(_ gone: [CGWindowID: Bool]) {
        guard trusted, !screenLocked else { return }
        func mayBeClosed(_ wid: CGWindowID, _ bid: String, _ window: AXUIElement?) -> Bool {
            if gone[wid] == true { return true }
            guard let window, Apps.running(bid)?.isHidden == false else { return false }
            return AX.isInvalidWindow(window)
        }
        let tabs = gone.keys.compactMap { wid in tab(for: wid)?.tab }.filter { tab in tab.wid.map { mayBeClosed($0, tab.bid, tab.window) } == true }
        let freedIDs = gone.keys.filter { wid in freed[wid].map { mayBeClosed(wid, $0.saved.bid, $0.window) } == true }
        guard !tabs.isEmpty || !freedIDs.isEmpty else { return }
        checkClosedWindows(tabs, verifyAX: tabs, freedIDs: freedIDs,
                           activate: tabs.contains { Apps.running($0.bid)?.isActive == true })
    }

    func checkClosedWindows(_ tabs: [Tab], verifyAX: [Tab], freedIDs: [CGWindowID] = [], activate: Bool = false,
                            checkNative: Bool = true) {
        guard !screenLocked else { return }
        let wids = tabs.compactMap(\.wid) + freedIDs
        guard !wids.isEmpty, let presence = Screens.windowPresence(wids) else { return }
        let checked = Set(wids)
        if checkNative {
            // Merge All Windows can leave focus unchanged and emit no AX notification. Reuse
            // the close check's server snapshot to look only at apps with a suspicious window.
            let candidates = tabs.compactMap { tab -> String? in
                guard let wid = tab.wid, presence[wid] != true, !tab.minimized else { return nil }
                return tab.bid
            } + freedIDs.compactMap { wid in
                guard presence[wid] != true, let entry = freed[wid], !entry.minimized else { return nil }
                return entry.saved.bid
            }
            for bid in Set(candidates) {
                guard let watch = appWatches[bid], let app = Apps.running(bid) else { continue }
                if !app.isHidden || watch.nativeTabs.keys.contains(where: { id in
                    guard checked.contains(id), presence[id] != true,
                          let element = tab(for: id)?.tab.window ?? freed[id]?.window else { return false }
                    return AX.isInvalidWindow(element)
                }) {
                    reconcileNativeTabs(watch, app: app)
                }
            }
        }
        var closed = Set(tabs.filter {
            // The restore deadline owns unbound saved tabs until it can reconcile the complete batch.
            guard let id = $0.wid, checked.contains(id), tab(for: id)?.tab === $0 else { return false }
            return ($0.window != nil || appWatches[$0.bid]?.restore == nil) && WindowTabs.isMissing(id, from: presence)
        })
        for tab in verifyAX {
            guard let wid = tab.wid, self.tab(for: wid)?.tab === tab, presence[wid] == false,
                  let watch = retainedCloseWatch(wid: wid, bid: tab.bid, window: tab.window,
                                                 minimized: tab.minimized) else { continue }
            // A fresh element with the same ID supersedes a cached one that stopped answering.
            if let current = currentWindow(wid, watch: watch) {
                bindWindow(current, wid: wid, to: tab, watch: watch)
            } else {
                closed.insert(tab)
            }
        }
        let closedFreed = freedIDs.filter { wid in
            guard let entry = freed[wid] else { return false }
            if WindowTabs.isMissing(wid, from: presence) { return true }
            guard presence[wid] == false,
                  let watch = retainedCloseWatch(wid: wid, bid: entry.saved.bid, window: entry.window,
                                                 minimized: entry.minimized) else { return false }
            if let current = currentWindow(wid, watch: watch) {
                bindFreedWindow(current, wid: wid, watch: watch)
                return false
            }
            return true
        }
        guard !closed.isEmpty || !closedFreed.isEmpty else { return }
        // The session can lock before the notification reaches our run loop.
        guard !Self.sessionIsLocked else { return }
        let releasedApps = Set(closedFreed.compactMap(forgetFreedWindow))
        if !closed.isEmpty {
            removeClosedTabs(closed, activate: activate)
        } else {
            stopWatchingUnusedApps()
        }
        if !closedFreed.isEmpty { saveFreedWindows() }
        for bid in releasedApps { if let app = Apps.running(bid) { putAway(bid, app: app) } }
    }

    /// A failed frame can also mean the window is on another Space. Check once outside refresh.
    func checkFailedFrame(_ tab: Tab) {
        guard !tab.missingFrame, let wid = tab.wid else { return }
        tab.missingFrame = true
        DispatchQueue.main.async {
            guard self.tab(for: wid)?.tab === tab, tab.missingFrame else { return }
            self.checkClosedWindows([tab], verifyAX: [tab], activate: Apps.running(tab.bid)?.isActive == true)
        }
    }

    private func minimize(_ tab: Tab, in g: TabGroup, activate: Bool) {
        let wasShown = g.shownTabs.contains(tab)
        tab.minimized = true
        guard wasShown else { return }
        let next = tab == g.activeTab ? nextAfterClosing(g, g.activeIndex) : g.activeIndex
        if g.split?.contains(tab) == true { g.endSplit() }
        if let next { switchTo(g, next, activate: activate) }
        else if let app = Apps.running(tab.bid) { putAway(tab.bid, app: app) }
        refreshAll()
        save()
    }

    func removeClosedTabs(_ closed: Set<Tab>, activate: Bool) {
        noteTabsClosing()
        detachTabs(closed, activate: activate)
        for bid in Set(closed.map(\.bid)) where !groups.contains(where: { $0.presentation?.previous?.bid == bid }) {
            if let app = Apps.running(bid) { putAway(bid, app: app) }
        }
        stopWatchingUnusedApps()
        updateHotKeys()
        refreshAll()
        save()
    }

    /// Detaches a batch by identity. Callers finish their changes before publishing the new groups.
    /// `keepsFocus`: a removed tab that was in front hands the focus to its group's next tab. Not when it's moving to
    /// another group, which shows it itself: the next tab's app would come up later and take the focus from it.
    func detachTabs(_ removedTabs: Set<Tab>, activate: Bool, keepsFocus: Bool = true, nativeMerge: Bool = false,
                    replacements: [Tab: Tab] = [:]) {
        guard !removedTabs.isEmpty else { return }
        for g in groups {
            let removed = g.tabs.filter(removedTabs.contains)
            guard !removed.isEmpty else { continue }
            let oldActive = g.activeTab
            let shown = g.shownTabs
            if removed.count == g.tabs.count, g.title == nil { g.title = g.name }
            let partner = oldActive.flatMap { g.partner(of: $0) }
            let lostShown = shown.contains(where: removedTabs.contains) || partner.map(removedTabs.contains) == true
            let selected = oldActive.flatMap { replacements[$0] }.flatMap { g.tabs.contains($0) ? $0 : nil }
            let next = selected ?? (oldActive.map(removedTabs.contains) == true
                ? nextAfterClosing(g, g.activeIndex, excluding: removedTabs).map { g.tabs[$0] } : oldActive)
            if let s = g.split, removedTabs.contains(s.left) || removedTabs.contains(s.right) {
                g.endSplit()
            }
            // Switch before removing tabs so the original frame and split curtain still have their old state.
            if !nativeMerge, lostShown, let next, let i = g.tabs.firstIndex(of: next) {
                let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                let justLost = frontLost.flatMap { Date().timeIntervalSince($0.at) < Timing.frontLostRecently ? $0.bid : nil }
                switchTo(g, i, activate: activate || keepsFocus && removed.contains { $0.bid == front || $0.bid == justLost })
            }
            if let presentation = g.presentation, removedTabs.contains(presentation.tab) {
                g.endPresentation()
            }
            for tab in removed {
                if let wid = tab.wid { parked.remove(wid) }
                appWatches[tab.bid]?.forget(tab)
                g.onScreen[tab] = nil
                if let covered = whenCovered.removeValue(forKey: tab) { DispatchQueue.main.async(execute: covered) }
                if lastFocused[tab.bid] == tab.id { lastFocused[tab.bid] = nil }
                if g.opening == tab { g.pendingOpen = nil }
            }
            let oldIndex = g.activeIndex
            g.tabs.removeAll(where: removedTabs.contains)
            // Without a next tab, the one that moved into the old position (or the new last one).
            g.activeTab = next.flatMap { g.tabs.contains($0) ? $0 : nil }
                ?? (g.tabs.isEmpty ? nil : g.tabs[min(oldIndex, g.tabs.count - 1)])
            if nativeMerge, lostShown, selected == nil, let next, next.bid != oldActive?.bid {
                switchTo(g, g.activeIndex, activate: false)
            }
        }
    }
}
