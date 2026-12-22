import AppKit
import ApplicationServices
import Carbon.HIToolbox

// MARK: - Controller

final class Huddle: NSObject, NSMenuDelegate {
    static let shared = Huddle()

    var groups: [TabGroup] = [] { didSet { tabsChanged() } }
    let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let me = Bundle.main.bundleIdentifier ?? ""
    var suppressUntil = Date.distantPast
    var switchTarget: Tab?
    var appWatches: [String: AppWatch] = [:]
    var parked = Set<CGWindowID>()
    var freed: [CGWindowID: FreedWindow] = [:] { didSet { watchWindowsSoon() } }
    var lastFocused: [String: UUID] = [:]
    var lastFront: String?          // the app that was frontmost before the latest activation
    /// The app that last lost the front, and when. Quitting the front app (or closing its last window)
    /// makes macOS activate another one, often another group's app behind it, and that activation arrives
    /// first: the closed tab is removed while handling it. Measured with Discord: its window vanishes,
    /// the next app activates, Discord deactivates, and it terminates 7 ms later. detachTabs uses this to
    /// bring the group's next tab to the front, as if the app were still in front.
    var frontLost: (bid: String, at: Date)?
    var trusted = false
    private(set) var screenLocked = false
    private var needsInitialRestore = true
    static var sessionIsLocked: Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return session?["CGSSessionScreenIsLocked"] as? Bool == true
    }
    var tick = 0
    var displayLink: CADisplayLink?
    var mouseMonitor: Any?
    private var lastSaved: [SavedGroup]?
    /// The groups as they were before the latest run of closing tabs, and when its last one closed (see stop).
    private var beforeClosing: (groups: [SavedGroup], last: Date)?
    var hotKeys: [EventHotKeyRef?] = []
    var groupHotKeys: [EventHotKeyRef?] = []
    /// The group whose app was in front last: where ⌘⇧J/⌘⇧K start from when no grouped app is in front.
    var lastGroup: UUID?
    /// What the last occlusion check saw (see updateOcclusion), to skip checks when nothing changed.
    var occlusionSeen: (ids: [CGWindowID], bars: [CGRect], mouseDown: Bool, tick: Int)?
    /// Every tab by its window's number (see tab(for:)). Dropped whenever tabs change (a tab added, removed or
    /// bound to another window) and rebuilt on the next lookup, never per tick.
    private var tabsByWID: [CGWindowID: (group: TabGroup, tab: Tab)]?

    func start() {
        statusItem.button?.image = NSImage(systemSymbolName: "rectangle.stack", accessibilityDescription: "Huddle")
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(self, selector: #selector(appActivated(_:)), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        nc.addObserver(self, selector: #selector(appLaunched(_:)), name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        nc.addObserver(self, selector: #selector(appTerminated(_:)), name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        nc.addObserver(self, selector: #selector(spaceChanged), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        nc.addObserver(self, selector: #selector(appHidden(_:)), name: NSWorkspace.didHideApplicationNotification, object: nil)
        nc.addObserver(self, selector: #selector(appUnhidden(_:)), name: NSWorkspace.didUnhideApplicationNotification, object: nil)
        let distributed = DistributedNotificationCenter.default()
        distributed.addObserver(self, selector: #selector(screenDidLock(_:)), name: .init("com.apple.screenIsLocked"), object: nil)
        distributed.addObserver(self, selector: #selector(screenDidUnlock(_:)), name: .init("com.apple.screenIsUnlocked"), object: nil)
        screenLocked = Self.sessionIsLocked

        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        trusted = AXIsProcessTrustedWithOptions(opts)
        AX.limitWaiting()

        load()
        loadFreedWindows()
        registerHotKeys()
        if !screenLocked { _ = DockBadges.poll(groupedBids) }

        // Per-frame work (following drags) only runs while a mouse button is down; it's
        // paused the rest of the time to save battery.
        if let link = NSScreen.main?.displayLink(target: self, selector: #selector(displayTick)) {
            link.isPaused = true
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged]) { _ in
            Huddle.shared.displayLink?.isPaused = false
        }
        // Everything else: 5×/s, with most work done less often (see slowTick). What has to happen at
        // once comes from notifications instead: app activation, hide/unhide, Space changes, and the
        // active window being moved, resized, closed or minimized.
        let timer = Timer(timeInterval: 0.2, repeats: true) { _ in Huddle.shared.slowTick() }
        timer.tolerance = 0.05          // lets macOS batch this wakeup with others
        RunLoop.main.add(timer, forMode: .common)
        updateFastTimer()

        if trusted { restoreGroups() }
    }

    /// 20×/s, but only while something needs it: auto-hide (watching for the pointer at a window's top
    /// edge), or no display link (then drags are followed here).
    var fastTimer: Timer?
    func updateFastTimer() {
        let want = !screenLocked && (Prefs.autoHide || displayLink == nil || groups.contains { $0.autoHides })
        guard want != (fastTimer != nil) else { return }
        fastTimer?.invalidate()
        fastTimer = nil
        guard want else { return }
        let t = Timer(timeInterval: 1.0 / 20, repeats: true) { _ in Huddle.shared.fastTick() }
        t.tolerance = 0.01
        RunLoop.main.add(t, forMode: .common)
        fastTimer = t
    }

    /// Call before tabs go because their window or app did. In a logout or restart the other apps can quit before
    /// Huddle, taking their tabs along, and nothing says so ahead of time: `willPowerOffNotification` only comes
    /// with Huddle's own quit event. So the groups from before the closing started are kept for `stop`.
    func noteTabsClosing() {
        let now = Date()
        if let run = beforeClosing, now.timeIntervalSince(run.last) < Timing.sessionEndRun { beforeClosing?.last = now }
        else { beforeClosing = (savedGroups(), now) }
    }

    func stop(sessionEnding: Bool) {
        if sessionEnding, let run = beforeClosing, Date().timeIntervalSince(run.last) < Timing.sessionEndRun {
            write(run.groups)
        } else {
            save()
        }
        appWatches.removeAll()
        guard !screenLocked, !Self.sessionIsLocked else { return }
        var seen = Set<String>()
        for g in groups {
            for bid in g.bids where seen.insert(bid).inserted {
                if let app = Apps.running(bid), app.isHidden { app.unhide() }
            }
        }
        // Windows Huddle minimized: left in the Dock, the next launch would take them for ones you minimized.
        for wid in parked {
            if let w = tab(for: wid)?.tab.window { _ = AX.setMinimized(w, false) }
        }
    }

    func restoreGroups() {
        guard !screenLocked else { return }
        needsInitialRestore = false
        restoreRunningApps(present: false)
        saveFreedWindows()
        for g in groups where g.activeTab?.window != nil && g.activeTab?.minimized == false { switchTo(g, g.activeIndex, activate: false) }
        after(Timing.resyncHiddenAfterRestore) { self.syncPutAwayFrames() }
    }
    @objc private func screenDidLock(_ note: Notification) {
        screenLocked = true
        updateFastTimer()
        for watch in appWatches.values { pauseRestore(watch) }
        displayLink?.isPaused = true
        whenCovered.removeAll()
        for g in groups {
            if g.presentation != nil { needsInitialRestore = true }
            g.endPresentation()
            g.pendingOpen = nil
        }
        SplitCurtain.shared.windowsInPlace()
    }

    @objc private func screenDidUnlock(_ note: Notification) {
        screenLocked = false
        updateFastTimer()
        for g in groups { for tab in g.tabs where tab.provisional || g.opening == tab { startOpenDeadline(tab) } }
        guard trusted else { return }
        if needsInitialRestore {
            restoreGroups()
        } else {
            restoreRunningApps(present: true)
            refreshAll()
        }
    }
    var mouseWasDown = false
    var dragProbed: String?
    var draggedWindow: (window: AXUIElement, wid: CGWindowID, start: CGRect)?
    var dropWindow: WindowChoice?
    var movingWindow = false
    var dropGroup: TabGroup?
    /// Things to do to a tab's app once a tab switch has put another app in front of it, so its window
    /// never vanishes with nothing in its place. Run by hideOthers.
    var whenCovered: [Tab: () -> Void] = [:]

    // MARK: Main loop

    @objc func displayTick() {
        if screenLocked { displayLink?.isPaused = true; return }
        trackDrags(mouseDown: NSEvent.pressedMouseButtons != 0)
    }

    func fastTick() {
        guard !screenLocked else { return }
        if displayLink == nil { trackDrags(mouseDown: NSEvent.pressedMouseButtons != 0) }
        if trusted { updateAutoHide() }
    }

    /// Runs 5×/s. Mostly a safety net: the notifications handle the moments you'd notice.
    func slowTick() {
        guard !screenLocked else { return }
        tick += 1
        if tick % 10 == 0 {                                         // every 2 s
            let was = trusted
            trusted = AXIsProcessTrusted()
            if trusted && !was { restoreGroups() }
        }
        if tick % 5 == 0 { updateHotKeys() }     // also on every app activation (appActivated)
        updateFastTimer()          // on while any bar auto-hides (also a split showing in a sidebar group)
        guard trusted, !groups.isEmpty || !freed.isEmpty else { return }
        var all = tick % 5 == 0                                     // every group once a second
        if tick % 8 == 0, DockBadges.poll(groupedBids) { all = true }   // unread badges, every 1.6 s
        // A fallback, every 5 s: WindowEvents and AppWatch catch closes as they happen, but a native tab merge
        // can go unreported, and so can a close while the app doesn't answer.
        if tick % 25 == 0 {
            let tabs = groups.flatMap(\.tabs)
            checkClosedWindows(tabs, verifyAX: tabs, freedIDs: Array(freed.keys))
        }
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        // The group you're using refreshes every tick (5×/s); the others once a second.
        for g in groups where all || g.activeTab?.bid == front || front == me { refresh(g) }
        updateOcclusion()
        if tick % 5 == 0 { syncPutAwayFrames() }
        if tick % 20 == 0 { save() }
    }

    @objc func refreshAll() {
        guard trusted, !screenLocked else { return }
        for g in groups { refresh(g) }
        updateOcclusion(force: true)
    }

    /// The tabs sit above every app window now, so a group whose window is behind another window (e.g.
    /// another group's, at the same spot) would show its tabs over that window. A group's tabs hide while
    /// the window edge next to them is covered by any window that isn't the group's own.
    ///
    /// Reading every window's frame is the costly part, so it's skipped when the window order, the bars and
    /// the mouse are all as they were, except once a second (windows moved by the keyboard or by their app).
    /// App activations, Space changes and tab switches come through refreshAll, which always checks.
    func updateOcclusion(force: Bool = false) {
        let bars = groups.map { $0.bar.isVisible ? $0.bar.frame : .zero }
        guard bars.contains(where: { $0 != .zero }) else {
            occlusionSeen = nil
            for g in groups where g.presentation == nil { g.bar.setOccluded(false) }
            return
        }
        let ids = Screens.onScreenIDs()
        let mouseDown = NSEvent.pressedMouseButtons != 0
        if !force, let seen = occlusionSeen, !mouseDown, !seen.mouseDown, seen.ids == ids, seen.bars == bars,
           tick - seen.tick < 5 { return }
        occlusionSeen = (ids, bars, mouseDown, tick)
        let (stack, have) = Screens.windowStack()
        var onScreen: [(bar: TabBar, depth: Int)] = []
        var raised = false   // a bar that comes back is ordered front, so `have` no longer holds
        for g in groups {
            guard g.presentation == nil else { continue }
            guard g.bar.isVisible,
                  let depth = stack.firstIndex(where: { g.shownWIDs.contains($0.id) }) else {
                g.bar.setOccluded(false)
                continue
            }
            // Where the tabs are (the panel, which also reaches over the window's corners), against the
            // windows in front of the group's own. Exclude its stacked and arriving tabs by window ID.
            // Until the switch puts away the old window it can still cover the new window's bar edge.
            // A window of one of the group's apps that no group has and that isn't freed (one just opening,
            // before it's a tab) doesn't count either: it closed a hover-expanded sidebar as it appeared.
            let pids = Set(g.bids.compactMap { Apps.running($0)?.processIdentifier })
            var grouped: [CGRect] = [], loose: [CGRect] = []
            for w in stack[..<depth] {
                if let owner = tab(for: w.id)?.group {
                    if owner !== g { grouped.append(w.frame) }
                } else if freed[w.id] != nil || !pids.contains(w.pid) {
                    loose.append(w.frame)
                }
            }
            // The panel's frame from the same read as the windows. During a Space switch every frame in that
            // read includes the slide offset, but `bar.frame` doesn't: against it, the outgoing Space's windows
            // still covered the incoming bar, which hid it for most of the slide.
            let barID = CGWindowID(g.bar.windowNumber)
            let barFrame = have.first { $0.id == barID }?.frame ?? Screens.flip(g.bar.frame)
            let covered = Geometry.tabsCovered(panel: barFrame, strip: g.bar.restingArea(in: barFrame), byGrouped: grouped, byLoose: loose)
            if g.bar.occluded && !covered { raised = true }
            g.bar.setOccluded(covered)
            if !covered { onScreen.append((g.bar, depth)) }
        }
        // The bars all float at the same level, so among themselves they'd stack in whatever order they were
        // last brought forward. Stack them like their windows: the group whose window is in front, in front.
        let want = onScreen.sorted { $0.depth < $1.depth }.map(\.bar)
        guard want.count > 1 else { return }
        // Restack in the same pass as a bar coming back. Comparing against the order read before it was
        // ordered front left it over the front group's bar until the next check (after Mission Control,
        // the other group's tabs showed for ~0.2 s).
        if !raised {
            let order = have.map(\.id)
            let actual = want.sorted { (order.firstIndex(of: CGWindowID($0.windowNumber)) ?? .max) < (order.firstIndex(of: CGWindowID($1.windowNumber)) ?? .max) }
            guard actual != want else { return }
        }
        for k in 1..<want.count { want[k].order(.below, relativeTo: want[k - 1].windowNumber) }
    }

    @objc func spaceChanged() {
        guard !screenLocked else { return }
        refreshAll()
        after(Timing.spaceSettle) {
            if self.trusted { self.reconnectWaitingTabs() }
            self.refreshAll()
        }
    }

    private func restoreRunningApps(present: Bool) {
        for bid in trackedBids {
            if let app = Apps.running(bid) { startRestore(app, bid: bid, present: present) }
        }
    }

    private func reconnectWaitingTabs() {
        guard !screenLocked else { return }
        for bid in trackedBids {
            if let app = Apps.running(bid) { reconnectKnownWindows(app, bid: bid) }
        }
    }

    /// The apps with a tab in any group or a freed window.
    var trackedBids: Set<String> { groupedBids.union(freed.values.map { $0.saved.bid }) }

    /// The apps with a tab in any group.
    var groupedBids: Set<String> {
        if let cachedGroupedBids { return cachedGroupedBids }
        var bids = Set<String>()
        for g in groups { for tab in g.tabs { bids.insert(tab.bid) } }
        cachedGroupedBids = bids
        return bids
    }

    private var cachedGroupedBids: Set<String>?

    private var cachedNonemptyGroups: [TabGroup]?
    var nonemptyGroups: [TabGroup] {
        if let cachedNonemptyGroups { return cachedNonemptyGroups }
        let groups = groups.filter { !$0.tabs.isEmpty }
        cachedNonemptyGroups = groups
        return groups
    }

    func tabsChanged() {
        tabsByWID = nil
        cachedGroupedBids = nil
        cachedNonemptyGroups = nil
        watchWindowsSoon()
    }

    private var watchingWindowsSoon = false
    /// Tabs and freed windows often change several at a time; the window server hears about the result once.
    private func watchWindowsSoon() {
        guard !watchingWindowsSoon else { return }
        watchingWindowsSoon = true
        DispatchQueue.main.async {
            self.watchingWindowsSoon = false
            WindowEvents.watch(Set(self.groups.flatMap { $0.tabs.compactMap(\.wid) }).union(self.freed.keys))
        }
    }

    /// The tab whose window is `wid`, and its group.
    func tab(for wid: CGWindowID) -> (group: TabGroup, tab: Tab)? {
        if tabsByWID == nil {
            var m: [CGWindowID: (group: TabGroup, tab: Tab)] = [:]
            for g in groups { for t in g.tabs { if let w = t.wid { m[w] = (g, t) } } }
            tabsByWID = m
        }
        return tabsByWID?[wid]
    }

    /// Updates move/resize registrations only when the set of on-screen tabs changes.
    private func trackOnScreen(_ g: TabGroup, _ frames: [Tab: CGRect]) {
        for tab in g.onScreen.keys where frames[tab] == nil {
            if let window = tab.window { appWatches[tab.bid]?.setMoving(false, window: window) }
        }
        for tab in frames.keys where g.onScreen[tab] == nil {
            if let window = tab.window { appWatches[tab.bid]?.setMoving(true, window: window) }
        }
        g.onScreen = frames
    }

    private func hideBar(_ g: TabGroup) {
        if !g.onScreen.isEmpty { trackOnScreen(g, [:]) }
        g.shownWIDs = []
        g.bar.hide()
    }

    /// A shown tab's window gave no frame: hide the bar if it already failed, else check whether it closed.
    /// A hung app's window is still there, so its bar stays, to switch to another tab with.
    private func frameLost(_ tab: Tab, in g: TabGroup) {
        if AX.isHung(tab.pid) { return }
        if tab.missingFrame { hideBar(g) } else { checkFailedFrame(tab) }
    }

    // MARK: Refresh

    func refresh(_ g: TabGroup) {
        let now = Date()
        let arriving = g.presentation != nil || (now < suppressUntil && switchTarget == g.activeTab && switchTarget != nil)
        let settled = !arriving && now > suppressUntil
        // Consult focus only when the selected window can't be showing. A visible app may have
        // several stacked windows, or its focused window may belong to another group.
        if settled, let cur = g.activeTab, cur.minimized || Apps.running(cur.bid)?.isHidden != false {
            for bid in g.bids {
                guard Apps.running(bid)?.isHidden == false, let watch = appWatches[bid],
                      let window = AX.element(watch.application, kAXFocusedWindowAttribute),
                      let wid = AX.windowID(window), let entry = self.tab(for: wid), entry.group === g,
                      entry.tab.window != nil, !entry.tab.minimized, g.tabs.contains(entry.tab) else { continue }
                g.activeTab = entry.tab
                break
            }
        }
        g.bar.update(g)
        // Hold the panel and its old frame until the app-shown event finishes placing the window.
        if g.presentation?.isWaiting == true { return }
        guard let tab = g.activeTab, Apps.running(tab.bid)?.isHidden == false, !tab.minimized,
              let w = tab.window, let wid = tab.wid else {
            if !arriving { hideBar(g) }
            return
        }
        guard let (frame, fullScreen) = AX.frameAndFullScreen(w) else {
            if !arriving { frameLost(tab, in: g) }
            return
        }
        guard !fullScreen else {
            if !arriving { hideBar(g) }
            return
        }
        guard let space = Spaces.of(Int(wid)) else {
            // A silent native merge can take the old selection off its Space while its AX frame
            // remains readable. Give the existing failed-window check a chance to rebind it.
            if !arriving { frameLost(tab, in: g) }
            return
        }
        tab.missingFrame = false
        var f = frame
        g.activeWID = wid
        let pair = g.isSplitShowing
        let canFixFrame = settled && now.timeIntervalSince(g.lastFrameFix) > Timing.frameFixInterval
        if canFixFrame {
            // Fallback for apps that don't send move/resize notifications: fix it up after the
            // mouse is released (at most once a second).
            let fixed = Screens.clampBelowBar(f, previous: g.slot(tab), room: g.room)
            if fixed != f, NSEvent.pressedMouseButtons == 0 {
                g.lastFrameFix = now
                AX.setFrame(w, fixed)
                f = AX.frame(w) ?? f
            }
        }
        // A side of a split covers only part of the group frame, so it doesn't define it.
        if settled, !pair, f != g.frame { g.frame = f }
        // The other side of a showing split: the bar spans both windows.
        var area = f
        var wids = [wid]
        var onScreen = [tab: f]
        if pair, let p = g.partner(of: tab), Apps.running(p.bid)?.isHidden == false,
           let pw = p.window, let pwid = p.wid {
            guard let (pf, partnerFullScreen) = AX.frameAndFullScreen(pw) else {
                if !arriving { frameLost(p, in: g) }
                return
            }
            p.missingFrame = false
            // The other side went full screen (onto its own Space): no bar until it's back in its slot.
            if partnerFullScreen { hideBar(g); return }
            area = f.union(pf)
            // Drag tracking compares frames in array order. Focus changes keep the sides in place.
            wids = g.split?.left == tab ? [wid, pwid] : [pwid, wid]
            onScreen[p] = pf
            // Fallback for apps that don't send move/resize notifications: if a side isn't in its slot
            // once the mouse is up, fit the pair together (at most once a second).
            if canFixFrame, g.lastFrameFix != now, !g.dragging, NSEvent.pressedMouseButtons == 0,
               f != g.slot(tab) || pf != g.slot(p) {
                g.lastFrameFix = now
                scheduleReconcile(g)
            }
        }
        trackOnScreen(g, onScreen)
        g.shownWIDs = wids
        let bar = g.bar
        // Position from the Accessibility frame. The window server's live frame is only used just
        // after a drag, when AX can lag. During a Space switch the live frame includes the slide
        // offset, which macOS also applies to the bar (it's on the same Space), so following it made
        // the bar trail behind the window and pop in at the end.
        if sidebarHeld(g) { return }           // the sidebar may be following the window's edge (trackDrags)
        let live = now < g.liveUntil ? Self.liveUnion(wids) : nil
        // Revealed or not: always, unless it auto-hides. Set before it moves, so a bar that's about to float
        // over the window (a split just showed in a sidebar group) never shows there by surprise.
        let reveal = !g.autoHides || g.revealed
        if reveal != bar.revealed { bar.setRevealed(reveal, animated: false) }
        // While the sidebar waits for a pair to finish showing, it stays next to the old window's frame.
        bar.position(for: g.holdDock ? (g.frame ?? area) : (live ?? area), g)
        // Ordered in invisibly, moved to the window's Space, then shown: so it never appears on the wrong one.
        let justShown = bar.orderInInvisibly()
        // The bar's Space only changes when Huddle moves it, so it's only asked once a second.
        if bar.space != space || tick % 5 == 0 {
            if Spaces.of(bar.windowNumber) != space { Spaces.move(bar.windowNumber, to: space) }
            bar.space = space
        }
        if justShown {
            bar.setRevealed(reveal, animated: false)
            bar.settleAlpha()
        }
    }

    /// The window server frame spanning all of `wids`.
    static func liveUnion(_ wids: [CGWindowID]) -> CGRect? {
        let frames = Screens.liveBounds(wids)
        guard !frames.isEmpty, wids.allSatisfy({ frames[$0] != nil }) else { return nil }
        return frames.values.reduce(CGRect.null) { $0.union($1) }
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

    /// Match the group frame after it moves, including siblings stacked behind the active window.
    func syncPutAwayFrames() {
        guard trusted, !screenLocked, NSEvent.pressedMouseButtons == 0, Date() > suppressUntil else { return }
        for g in groups {
            guard g.presentation == nil, let f = g.frame, f != g.syncedFrame else { continue }
            let shown = g.shownTabs
            for t in g.tabs where !shown.contains(t) && !t.minimized {
                guard let app = Apps.running(t.bid), let w = t.window else { continue }
                if app.isHidden {
                    if !setSlot(g, t, w) { splitRefused(g); setSlot(g, t, w) }
                } else if let sibling = g.shownTab(of: t.bid, among: shown) {
                    stack(t, behind: sibling, in: g)
                }
            }
            g.syncedFrame = f
        }
    }

    // MARK: App events

    @objc func appActivated(_ n: Notification) {
        guard !screenLocked, let app = n.app,
              let bid = app.bundleIdentifier, bid != me else { return }
        if trusted, groupedBids.contains(bid) || appWatches[bid] != nil {
            reconnectKnownWindows(app, bid: bid)
            if let watch = appWatches[bid], watch.pid == app.processIdentifier { appFocusChanged(app, watch: watch, activated: true) }
        }
        if let previous = lastFront, previous != bid { frontLost = (previous, Date()) }
        lastFront = bid
        updateHotKeys()
        refreshAll()
    }

    @objc func appUnhidden(_ n: Notification) {
        guard !screenLocked else { return }
        if let app = n.app, let bid = app.bundleIdentifier {
            if isAwaitingShow(of: bid) {
                // The AX event will raise the target and refresh at the end of the switch. Don't make
                // unrelated AX calls ahead of it while the old sibling might be in front.
                if appWatches[bid]?.observesShown != true { applicationShown(bid) }
                return
            }
            if let watch = appWatches[bid], watch.observesShown != true { followShownApp(app, watch: watch) }
        }
        refreshAll()
    }

    /// An app that something else unhid and activated (a notification click, the Dock): its activation
    /// arrived while it was still hidden, when its focused window can't be followed, and unhiding doesn't
    /// change its focused window, so no focus event comes either. Follow it once it's shown.
    func followShownApp(_ app: NSRunningApplication, watch: AppWatch) {
        guard trusted, app.isActive, !app.isHidden else { return }
        appFocusChanged(app, watch: watch, activated: true)
    }

    /// ⌘H on a side of the split that's showing hides the other side too: the pair hides as a unit.
    @objc func appHidden(_ n: Notification) {
        guard !screenLocked else { return }
        if let app = n.app, let bid = app.bundleIdentifier {
            for g in groups where g.isSplitShowing {
                guard let s = g.split, s.left.bid != s.right.bid else { continue }
                let other = s.left.bid == bid ? s.right.bid : (s.right.bid == bid ? s.left.bid : nil)
                if let other, let pa = Apps.running(other), !pa.isHidden { pa.hide() }
            }
        }
        refreshAll()
    }

    @objc func appLaunched(_ n: Notification) {
        guard trusted, !screenLocked, let app = n.app,
              let bid = app.bundleIdentifier, groupedBids.contains(bid) else { return }
        startRestore(app, bid: bid, present: true)
        refreshAll()
    }

    @objc func appTerminated(_ n: Notification) {
        guard let app = n.app,
              let bid = app.bundleIdentifier else { return }
        let released = freed.values.filter { $0.saved.bid == bid && $0.saved.pid == app.processIdentifier }.map(\.saved.wid)
        for wid in released { forgetFreedWindow(wid) }
        if !released.isEmpty { saveFreedWindows() }
        guard appWatches[bid].map({ $0.pid == app.processIdentifier }) ?? true else { return }
        appWatches[bid]?.finishRestore()
        appWatches[bid] = nil
        let tabs = tabs(of: bid).map(\.tab)
        if !tabs.isEmpty { removeClosedTabs(Set(tabs), activate: false) }
    }

    // MARK: Persistence

    /// Saves the groups (see SavedGroup: `main`'s build still reads them).
    func save() {
        guard !screenLocked else { return }
        write(savedGroups())
    }

    private func savedGroups() -> [SavedGroup] {
        groups.map { g in
            let tabs = g.tabs.filter { !$0.provisional }      // a window that never opens leaves nothing behind
            let bids = TabGroup.bids(of: tabs)
            let legacySplit = g.split.flatMap { $0.left.bid == $0.right.bid ? nil : [$0.left.bid, $0.right.bid] }
            return SavedGroup(title: g.title, id: g.id, members: bids, active: g.activeTab.flatMap { bids.firstIndex(of: $0.bid) } ?? 0,
                              frame: g.frame, split: legacySplit, ratio: g.split.map { Double($0.ratio) },
                              placement: g.placement == .top ? nil : g.placement.rawValue, sidebarWidth: Double(g.sidebarWidth),
                              symbol: g.symbol, tabs: tabs.map(\.saved),
                              activeTab: g.activeTab.flatMap { $0.provisional ? nil : $0.id },
                              splitTabs: g.split.map { [$0.left.id, $0.right.id] })
        }
    }

    private func write(_ saved: [SavedGroup]) {
        guard saved != lastSaved, let data = try? JSONEncoder().encode(saved), !Self.sessionIsLocked else { return }
        UserDefaults.standard.set(data, forKey: "groups")
        lastSaved = saved
    }

    func load() {
        guard let data = UserDefaults.standard.data(forKey: "groups"),
              let saved = try? JSONDecoder().decode([SavedGroup].self, from: data) else { return }
        lastSaved = saved
        groups = saved.map { s in
            let r = s.restore { t in
                guard let a = Apps.running(t.bid) else { return false }
                return t.matches(pid: a.processIdentifier, launchDate: a.launchDate)
            }
            let g = TabGroup(id: s.id, tabs: r.tabs.map { Tab(id: $0.id, bid: $0.bid, wid: $0.wid, title: $0.title,
                                                                        pid: $0.pid, launchDate: $0.launchDate) }, active: r.active)
            g.title = s.title
            g.symbol = s.symbol
            g.placement = s.placement.flatMap(TabPlacement.init) ?? .top
            if let w = s.sidebarWidth { g.sidebarWidth = Geometry.snapWidth(CGFloat(w)) }
            // Saved under a shorter tab bar (or none, or a narrower sidebar), the frame may reach into
            // the tabs' space.
            g.frame = s.frame.map { Screens.restored($0, g.room) }
            if let ids = r.split, let left = g.tab(ids[0]), let right = g.tab(ids[1]) {
                g.split = Split(left: left, right: right, ratio: CGFloat(min(max(s.ratio ?? 0.5, 0.1), 0.9)))
                g.validateSplit()
            }
            return g
        }
    }
}

// MARK: - App entry

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) { Huddle.shared.start() }
    private var sessionEnding = false

    /// The quit event is only there to read here; by applicationWillTerminate it's gone.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        sessionEnding = Self.quitIsForSessionEnd
        return .terminateNow
    }
    func applicationWillTerminate(_ notification: Notification) { Huddle.shared.stop(sessionEnding: sessionEnding) }

    /// Whether macOS is quitting Huddle for a logout, restart or shutdown: its quit event says why.
    private static var quitIsForSessionEnd: Bool {
        let event = NSAppleEventManager.shared().currentAppleEvent, key = AEKeyword(kAEQuitReason)
        guard let reason = event?.attributeDescriptor(forKeyword: key) ?? event?.paramDescriptor(forKeyword: key) else { return false }
        let ending = [kAELogOut, kAEReallyLogOut, kAEShowRestartDialog, kAERestart, kAEShowShutdownDialog, kAEShutDown]
        return ending.contains { OSType($0) == reason.enumCodeValue }
    }
}

@main
enum Main {
    static let delegate = AppDelegate()
    static func main() {
        let app = NSApplication.shared
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

extension Notification {
    /// The app an NSWorkspace notification is about.
    var app: NSRunningApplication? { userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication }
}
