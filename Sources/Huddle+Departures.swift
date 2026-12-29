import AppKit

/// What it was like just before a window or app went. Looked at when its tabs go, and when Huddle quits.
struct Departures {
    /// The app that last lost the front because its window went, and when. Quitting the front app (or closing its
    /// last window) makes macOS activate another one, often another group's app behind it, and that activation
    /// arrives first: the closed tab is removed while handling it. detachTabs uses this to bring the group's next
    /// tab to the front, as if the app were still in front. Nil when you switched away yourself: whatever that app
    /// does next, you stay where you are.
    var frontLost: (bid: String, at: Date)?
    /// The groups as they were before the latest run of closing tabs, and when its last one closed (see stop).
    var beforeClosing: (groups: [SavedGroup], last: Date)?
    /// Windows apps closed themselves within the last moments, in case the app is about to quit.
    var closings: [(pid: pid_t, version: String?, places: [SavedPlace], at: Date)] = []
    /// Apps that quit with tabs, by bundle ID, to put them back when the app returns. Saved.
    var quit: [String: SavedDeparture] = [:]
}

/// Tabs leaving their groups: their window closed, their app quit, or they moved.
extension Huddle {
    /// Another app came to the front. Asked now, not when the tab goes: by then an app you left on its own and one
    /// that lost the front by quitting look the same.
    func noteFrontLost(_ bid: String) {
        departures.frontLost = nil
        let shown = groups.flatMap(\.shownTabs).filter { $0.bid == bid }
        guard let tab = shown.first(where: { $0.id == lastFocused[bid] }) ?? shown.first, let wid = tab.wid,
              Departure.lostFrontByClosing(windowOpen: Spaces.isOpen(wid), appHidden: Apps.running(bid)?.isHidden == true,
                                           minimized: tab.minimized) else { return }
        departures.frontLost = (bid, Date())
    }

    @objc func appTerminated(_ n: Notification) {
        guard let app = n.app,
              let bid = app.bundleIdentifier else { return }
        let released = freed.values.filter { $0.saved.bid == bid && $0.saved.pid == app.processIdentifier }.map(\.saved.wid)
        for wid in released { forgetFreedWindow(wid) }
        if !released.isEmpty { saveFreedWindows() }
        guard appWatches[bid].map({ $0.pid == app.processIdentifier }) ?? true else { return }
        let tabs = Set(tabs(of: bid).map(\.tab))
        rememberQuit(of: bid, pid: app.processIdentifier, tabs: tabs)
        appWatches[bid]?.finishRestore()
        appWatches[bid] = nil
        if !tabs.isEmpty { removeClosedTabs(tabs, activate: false) }
        // An update can launch the new process before the old one is gone. Its launch was ignored then.
        if departures.quit[bid] != nil, !screenLocked, trusted,
           let next = NSRunningApplication.runningApplications(withBundleIdentifier: bid)
               .first(where: { $0.processIdentifier != app.processIdentifier && !$0.isTerminated }) {
            putBackTabs(of: next, bid: bid)
            if groupedBids.contains(bid) { startRestore(next, bid: bid, present: true) }
            refreshAll()
        }
    }

    // MARK: Putting an app back

    /// Call before removing tabs whose windows their app closed.
    func noteWindowsClosed(_ closed: Set<Tab>) {
        let now = Date()
        departures.closings.removeAll { now.timeIntervalSince($0.at) > Timing.closedBeforeQuit }
        let gone = closed.filter { !$0.closeAsked && $0.pid != nil }
        guard !gone.isEmpty else { return }
        let groups = savedGroups()
        for (pid, tabs) in Dictionary(grouping: gone, by: { $0.pid! }) {
            let ids = Set(tabs.map(\.id))
            departures.closings.append((pid, tabs.first.flatMap { appWatches[$0.bid]?.version },
                                        groups.compactMap { SavedPlace($0, leaving: ids) }, now))
        }
    }

    /// Remembers a quitting app's tabs, with those whose windows it closed on the way out.
    private func rememberQuit(of bid: String, pid: pid_t, tabs: Set<Tab>) {
        let now = Date()
        let closings = departures.closings.filter { $0.pid == pid && now.timeIntervalSince($0.at) <= Timing.closedBeforeQuit }
        departures.closings.removeAll { $0.pid == pid }
        let ids = Set(tabs.filter { !$0.closeAsked }.map(\.id))
        let last = ids.isEmpty ? [] : savedGroups().compactMap { SavedPlace($0, leaving: ids) }
        let places = SavedPlace.merged(closings.flatMap(\.places) + last)
        guard !places.isEmpty else { return }
        departures.quit[bid] = SavedDeparture(bid: bid, left: now, version: appWatches[bid]?.version ?? closings.last?.version,
                                              places: places)
        saveDepartures()
    }

    /// Puts a returned app's tabs back where they were, without windows: `startRestore` finds those. Whether or not
    /// it gets them back, what was remembered is used up.
    func putBackTabs(of app: NSRunningApplication, bid: String) {
        guard let departure = departures.quit.removeValue(forKey: bid) else { return }
        saveDepartures()
        guard !groupedBids.contains(bid),       // added to a group again meanwhile
              Departure.returns(left: departure.left, launched: app.launchDate ?? Date(), within: Timing.quitReturn,
                                oldVersion: departure.version, newVersion: Apps.version(app)) else { return }
        for place in departure.places {
            guard let g = groups.first(where: { $0.id == place.group }) else { continue }
            let back = place.tabs.map { Tab(id: $0.id, bid: $0.bid, title: $0.title) }
            let byID = Dictionary((g.tabs + back).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let wasEmpty = g.tabs.isEmpty
            g.tabs = Departure.order(g.tabs.map(\.id), returning: Set(back.map(\.id)), as: place.order).compactMap { byID[$0] }
            if wasEmpty, let active = place.active.flatMap(g.tab) { g.activeTab = active }
            if g.split == nil, let sides = place.split, sides.count == 2, let left = g.tab(sides[0]), let right = g.tab(sides[1]) {
                g.split = Split(left: left, right: right, ratio: CGFloat(min(max(place.ratio ?? 0.5, 0.1), 0.9)))
            }
            g.validateSplit()        // also when a tab came back between the two sides
            g.syncedFrame = nil
        }
        save()
    }

    /// Apps that came back while Huddle wasn't running or couldn't look (locked, or no Accessibility permission).
    func putBackReturnedApps() {
        for bid in departures.quit.keys {
            if let app = Apps.running(bid) { putBackTabs(of: app, bid: bid) }
        }
    }

    /// Drops what can't be put back any more: its groups are gone, or a group has the app (the groups were saved
    /// with its tabs, as in a logout).
    func loadDepartures() {
        let ids = Set(groups.map(\.id))
        for d in SavedDeparture.load(UserDefaults.standard.data(forKey: "departures"))
        where !groupedBids.contains(d.bid) && d.places.contains(where: { ids.contains($0.group) }) {
            departures.quit[d.bid] = d
        }
        saveDepartures()
    }

    private func saveDepartures() {
        if departures.quit.isEmpty {
            UserDefaults.standard.removeObject(forKey: "departures")
        } else if let data = try? JSONEncoder().encode(departures.quit.values.sorted { $0.bid < $1.bid }) {
            UserDefaults.standard.set(data, forKey: "departures")
        }
    }

    // MARK: Removing tabs

    /// Call before tabs go because their window or app did. In a logout or restart the other apps can quit before
    /// Huddle, taking their tabs along, and nothing says so ahead of time: `willPowerOffNotification` only comes
    /// with Huddle's own quit event. So the groups from before the closing started are kept for `stop`.
    func noteTabsClosing() {
        let now = Date()
        if let run = departures.beforeClosing, now.timeIntervalSince(run.last) < Timing.sessionEndRun { departures.beforeClosing?.last = now }
        else { departures.beforeClosing = (savedGroups(), now) }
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
                let justLost = departures.frontLost.flatMap { Date().timeIntervalSince($0.at) < Timing.frontLostRecently ? $0.bid : nil }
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

    /// Prefer the surviving side of the split, then the nearest tab with a window.
    func nextAfterClosing(_ g: TabGroup, _ i: Int, excluding: Set<Tab> = []) -> Int? {
        if g.tabs.indices.contains(i), let p = g.partner(of: g.tabs[i]), !excluding.contains(p),
           let pi = g.tabs.firstIndex(of: p), g.available(p) { return pi }
        return g.tabs.indices
            .filter { index in
                let tab = g.tabs[index]
                return index != i && !excluding.contains(tab) &&
                    (g.available(tab) || (tab.window != nil && tab.wid.map(parked.contains) == true))
            }
            .min { abs($0 - i) < abs($1 - i) }
    }
}
