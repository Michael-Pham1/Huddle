import AppKit
import ApplicationServices

final class AppRestore {
    var grace = RestoreGrace(duration: Timing.launchGrace)
    var deadline: DispatchWorkItem?
    var awaitingSnapshot = false
    var windows: [(info: TabRestore.Window, element: AXUIElement)] = []
    var reserved = Set<CGWindowID>()
}

extension Huddle {
    /// A launch or startup gets one grace window. At startup Huddle only knows the app's
    /// wall-clock age, so it grants the full interval from its first unlocked observation.
    func startRestore(_ app: NSRunningApplication, bid: String, present: Bool) {
        guard !screenLocked, !Self.sessionIsLocked, let watch = observeApp(app, bid: bid) else { return }
        if !watch.didStartRestore {
            watch.didStartRestore = true
            if tabs(of: bid).contains(where: { $0.tab.window == nil }) { watch.restore = AppRestore() }
        }
        guard let restore = watch.restore else {
            reconnectKnownWindows(app, bid: bid)
            return
        }
        restore.grace.resume(at: ProcessInfo.processInfo.systemUptime)
        scanRestoreWindows(watch, app: app, present: present, atDeadline: restore.awaitingSnapshot)
        if !restore.awaitingSnapshot { scheduleRestoreDeadline(watch, app: app) }
    }

    func pauseRestore(_ watch: AppWatch) {
        guard let restore = watch.restore else { return }
        restore.deadline?.cancel()
        restore.deadline = nil
        restore.grace.pause(at: ProcessInfo.processInfo.systemUptime)
    }

    private func scheduleRestoreDeadline(_ watch: AppWatch, app: NSRunningApplication) {
        guard let restore = watch.restore, restore.deadline == nil, !screenLocked, !Self.sessionIsLocked else { return }
        let work = DispatchWorkItem { [weak watch, weak restore] in
            guard let watch, let restore, self.appWatches[watch.bid] === watch, watch.restore === restore else { return }
            restore.deadline = nil
            if self.screenLocked || Self.sessionIsLocked {
                self.pauseRestore(watch)
            } else if self.trusted {
                self.scanRestoreWindows(watch, app: app, present: true, atDeadline: true)
            }
        }
        restore.deadline = work
        DispatchQueue.main.asyncAfter(deadline: .now() + restore.grace.timeLeft(at: ProcessInfo.processInfo.systemUptime),
                                      execute: work)
    }

    /// Keep the main-window fallback for Catalyst and apps whose other windows are on another Space.
    private func restoreElements(_ watch: AppWatch) -> (windows: [AXUIElement], answered: Bool) {
        let primary = AX.primaryWindowAttributes.compactMap { AX.element(watch.application, $0) }
        let (remaining, error) = AX.elementList(watch.application, kAXWindowsAttribute)
        return (primary + remaining, error == .success || error == .noValue || error == .attributeUnsupported)
    }

    private func scanRestoreWindows(_ watch: AppWatch, app: NSRunningApplication, present: Bool, atDeadline: Bool = false) {
        guard let restore = watch.restore else { return }
        let hidden = app.isHidden
        var windows: [(info: TabRestore.Window, element: AXUIElement)] = []
        var released: [(CGWindowID, AXUIElement)] = []
        var seen = Set<CGWindowID>()
        let (elements, answered) = restoreElements(watch)
        if answered { reconcileNativeTabs(watch, app: app, elements: elements, restoring: true) }
        for window in elements {
            guard let wid = AX.windowID(window), seen.insert(wid).inserted else { continue }
            if freed[wid] != nil {
                released.append((wid, window))
            } else if let entry = tab(for: wid) {
                if entry.tab.bid == watch.bid, entry.tab.window == nil {
                    windows.append((.init(wid: wid, title: AX.string(window, kAXTitleAttribute)), window))
                }
            } else if AX.acceptsTab(window, hidden: hidden) {
                windows.append((.init(wid: wid, title: AX.string(window, kAXTitleAttribute)), window))
            }
        }
        let pendingIDs = tabs(of: watch.bid).compactMap { $0.tab.window == nil ? $0.tab.wid : nil }
        let presence = Screens.windowPresence(pendingIDs)
        guard !screenLocked, !Self.sessionIsLocked else { return }
        restore.reserved = Set(pendingIDs.filter { presence == nil || presence?[$0] != nil })
        let currentElements = Set(windows.map(\.element))
        for old in restore.windows where !currentElements.contains(old.element) { watch.forgetRestoreTitle(old.element) }
        restore.windows = windows
        for (wid, window) in released { bindFreedWindow(window, wid: wid, watch: watch) }
        restore.awaitingSnapshot = atDeadline && !answered
        applyRestore(watch, app: app, present: present, atDeadline: atDeadline && answered)
    }

    /// Space changes can make a saved ID reachable again. Only reconnect known IDs here.
    func reconnectKnownWindows(_ app: NSRunningApplication, bid: String) {
        let pending = tabs(of: bid).compactMap { $0.tab.window == nil ? $0.tab.wid : nil }
        let pendingFreed = freed.values.filter { $0.saved.bid == bid && $0.window == nil }
        guard !pending.isEmpty || !pendingFreed.isEmpty, let watch = observeApp(app, bid: bid) else { return }
        let (elements, answered) = restoreElements(watch)
        let rebound = answered ? reconcileNativeTabs(watch, app: app, elements: elements, restoring: true) : []
        var wanted = Set(pending + pendingFreed.map(\.saved.wid)).union(rebound)
        for window in elements {
            guard let wid = AX.windowID(window), wanted.remove(wid) != nil else { continue }
            if freed[wid] != nil {
                bindFreedWindow(window, wid: wid, watch: watch)
            } else if let entry = tab(for: wid), entry.tab.saved.matches(pid: watch.pid, launchDate: watch.launchDate) {
                bindWindow(window, wid: wid, to: entry.tab, watch: watch)
                _ = completeOpen(in: entry.group, tab: entry.tab, app: app)
            }
            if wanted.isEmpty { break }
        }
    }

    func collectRestoreWindow(_ window: AXUIElement, wid: CGWindowID, watch: AppWatch, app: NSRunningApplication) -> Bool {
        guard let restore = watch.restore else { return false }
        if restore.awaitingSnapshot {
            scanRestoreWindows(watch, app: app, present: true, atDeadline: true)
        } else if !restore.windows.contains(where: { $0.info.wid == wid }) {
            restore.windows.append((.init(wid: wid, title: AX.string(window, kAXTitleAttribute)), window))
            applyRestore(watch, app: app, present: true)
        }
        return true
    }

    func restoreTitleChanged(_ window: AXUIElement, watch: AppWatch, app: NSRunningApplication) -> Bool {
        guard let restore = watch.restore,
              let index = restore.windows.firstIndex(where: { CFEqual($0.element, window) }) else { return false }
        if restore.awaitingSnapshot {
            scanRestoreWindows(watch, app: app, present: true, atDeadline: true)
            return true
        }
        let wid = restore.windows[index].info.wid
        restore.windows[index].info = .init(wid: wid, title: AX.string(window, kAXTitleAttribute))
        applyRestore(watch, app: app, present: true)
        return true
    }

    private func applyRestore(_ watch: AppWatch, app: NSRunningApplication, present: Bool, atDeadline: Bool = false) {
        guard let restore = watch.restore, !screenLocked, !Self.sessionIsLocked else { return }
        let bid = watch.bid
        let entries = tabs(of: bid)
        let waiting = entries.filter { $0.tab.window == nil }
        let windows = restore.windows.filter { candidate in
            let wid = candidate.info.wid
            return freed[wid] == nil && (tab(for: wid).map { $0.tab.bid == bid && $0.tab.window == nil } ?? true)
        }
        let expired = atDeadline && restore.grace.expired(at: ProcessInfo.processInfo.systemUptime, locked: screenLocked)
        if atDeadline && !expired { scheduleRestoreDeadline(watch, app: app) }
        let preferred = waiting.first { $0.group.opening == $0.tab }
            ?? waiting.first { $0.group.activeTab == $0.tab }
        let result = TabRestore.match(waiting.map { $0.tab.saved }, windows: windows.map(\.info),
                                      pid: watch.pid, launchDate: watch.launchDate, appName: Apps.name(bid),
                                      reserved: restore.reserved, finalize: expired,
                                      hasBoundTab: waiting.count < entries.count, preferred: preferred?.tab.id)
        let byID = Dictionary(uniqueKeysWithValues: windows.map { ($0.info.wid, $0.element) })
        var bound: [(TabGroup, Tab)] = []
        for (g, tab) in waiting {
            guard let wid = result.matches[tab.id], let window = byID[wid] else { continue }
            bindWindow(window, wid: wid, to: tab, watch: watch)
            bound.append((g, tab))
        }
        if !result.extras.isEmpty, let g = groupForNewWindow(bid) {
            for wid in result.extras {
                guard let window = byID[wid] else { continue }
                let tab = insertWindowTab(bid, in: g)
                bindWindow(window, wid: wid, to: tab, watch: watch)
                bound.append((g, tab))
            }
        }
        if expired || result.matches.count == waiting.count {
            watch.finishRestore()
        } else {
            let consumed = Set(result.matches.values).union(result.extras)
            restore.windows.removeAll { consumed.contains($0.info.wid) }
            for (_, window) in restore.windows { watch.observeRestoreTitle(window) }
        }
        let dropIDs = Set(result.drops)
        let dropped = Set(waiting.map(\.tab).filter { dropIDs.contains($0.id) })
        var clearedWindow = false
        if expired {
            for (_, tab) in waiting where tab.window == nil && !dropped.contains(tab) {
                if let wid = tab.wid, !restore.reserved.contains(wid) {
                    tab.wid = nil
                    clearedWindow = true
                }
            }
        }
        guard !bound.isEmpty || !dropped.isEmpty || clearedWindow else { return }

        var shown = Set<UUID>()
        for (g, _) in bound { g.syncedFrame = nil }
        if present {
            for (g, tab) in bound {
                if completeOpen(in: g, tab: tab, app: app) { shown.insert(g.id) }
            }
            for (g, tab) in bound where !tab.minimized && g.opening == nil && g.presentation == nil &&
                (g.activeTab == tab || g.partner(of: tab) == g.activeTab && g.isSplitShowing) {
                guard shown.insert(g.id).inserted else { continue }
                // Back as the other side of the pair that's showing: next to its partner, not on the Space you're on.
                if g.activeTab != tab, !app.isActive { bring(tab, in: g, app: app, to: space(of: g)) }
                switchTo(g, g.activeIndex, activate: false)
            }
            // You opened it yourself (from the Dock, say): its group follows, instead of the app hiding under you.
            // Its focused window may only settle after this, and then the focus event does the same.
            if !bound.isEmpty { app.isActive ? followShownApp(app, watch: watch) : putAway(bid, app: app) }
        }
        if dropped.isEmpty {
            refreshAll()
            save()
        } else {
            removeClosedTabs(dropped, activate: false)
        }
    }
}
