import AppKit
import QuartzCore
import ApplicationServices
import Carbon.HIToolbox
import ServiceManagement
import UniformTypeIdentifiers

// MARK: - Controller

final class Huddle: NSObject, NSMenuDelegate {
    static let shared = Huddle()

    var groups: [TabGroup] = []
    let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let me = Bundle.main.bundleIdentifier ?? ""
    var suppressUntil = Date.distantPast
    var switchTarget: String?
    var lastFront: String?          // the app that was frontmost before the latest activation
    var trusted = false
    var tick = 0
    var displayLink: CADisplayLink?
    var mouseMonitor: Any?
    var lastSaved: Data?
    var hotKeys: [EventHotKeyRef?] = []
    var groupHotKeys: [EventHotKeyRef?] = []
    /// The group whose app was in front last: where ⌘⇧J/⌘⇧K start from when no grouped app is in front.
    var lastGroup: UUID?
    /// What the last occlusion check saw (see updateOcclusion), to skip checks when nothing changed.
    var occlusionSeen: (ids: [CGWindowID], bars: [CGRect], mouseDown: Bool, tick: Int)?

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
        nc.addObserver(self, selector: #selector(refreshAll), name: NSWorkspace.didUnhideApplicationNotification, object: nil)

        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        trusted = AXIsProcessTrustedWithOptions(opts)

        load()
        registerHotKeys()
        _ = DockBadges.poll(Set(groups.flatMap(\.members)))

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
        let want = Prefs.autoHide || displayLink == nil || groups.contains { $0.autoHides }
        guard want != (fastTimer != nil) else { return }
        fastTimer?.invalidate()
        fastTimer = nil
        guard want else { return }
        let t = Timer(timeInterval: 1.0 / 20, repeats: true) { _ in Huddle.shared.fastTick() }
        t.tolerance = 0.01
        RunLoop.main.add(t, forMode: .common)
        fastTimer = t
    }

    func stop() {
        save()
        for g in groups { for bid in g.members { if let a = Apps.running(bid), a.isHidden { a.unhide() } } }
    }

    func restoreGroups() {
        for g in groups where Apps.running(g.activeBid) != nil { switchTo(g, g.active, activate: false) }
        after(Timing.resyncHiddenAfterRestore) { self.syncHiddenFrames() }
    }
    var mouseWasDown = false
    var dragProbed: String?
    var dragApp: (bid: String, wid: CGWindowID, start: CGRect)?
    var movingWindow = false
    var dropGroup: TabGroup?
    /// Things to do to an app once a tab switch has put another app in front of it, so its window
    /// never vanishes with nothing in its place. Keyed by bundle ID; run by hideOthers.
    var whenCovered: [String: () -> Void] = [:]

    // MARK: Main loop

    @objc func displayTick() { trackDrags(mouseDown: NSEvent.pressedMouseButtons != 0) }

    func fastTick() {
        if displayLink == nil { trackDrags(mouseDown: NSEvent.pressedMouseButtons != 0) }
        if trusted { updateAutoHide() }
    }

    /// Runs 5×/s. Mostly a safety net: the notifications handle the moments you'd notice.
    func slowTick() {
        tick += 1
        if tick % 10 == 0 {                                         // every 2 s
            let was = trusted
            trusted = AXIsProcessTrusted()
            if trusted && !was { restoreGroups() }
        }
        if tick % 5 == 0 { updateHotKeys() }     // also on every app activation (appActivated)
        updateFastTimer()          // on while any bar auto-hides (also a split showing in a sidebar group)
        guard trusted, !groups.isEmpty else { return }
        var all = tick % 5 == 0                                     // every group once a second
        if tick % 8 == 0, DockBadges.poll(Set(groups.flatMap(\.members))) { all = true }   // unread badges, every 1.6 s
        // Windows closed in the background, every 5 s. (Closing the window you're looking at is
        // caught the moment it happens; see windowGone.)
        if tick % 25 == 0 { updateWindowless() }
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        // The group you're using refreshes every tick (5×/s); the others once a second.
        let busy = groups.filter { all || $0.activeBid == front || front == me }
        if !busy.isEmpty {
            for g in busy { refresh(g) }
        }
        updateOcclusion()
        if tick % 5 == 0 { syncHiddenFrames() }
        // Sidebar rows show each tab's window title. The one on screen tells us when it changes; hidden
        // apps' titles change too (the Spotify web app's follows the track), so those are re-read.
        // Only every 10 s while no titles are on screen (icons-only strip: they're just in the tooltips); the
        // strip reads them all again as it expands.
        for g in groups where g.placement.isSide && tick % (g.bar.showsTitles ? 10 : 50) == 0 { updateTitles(g, g.members) }
        if tick % 20 == 0 { save() }
    }

    @objc func refreshAll() {
        guard trusted else { return }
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
        let ids = Screens.onScreenIDs()
        let bars = groups.map { $0.bar.isVisible ? $0.bar.frame : .zero }
        let mouseDown = NSEvent.pressedMouseButtons != 0
        if !force, let seen = occlusionSeen, !mouseDown, !seen.mouseDown, seen.ids == ids, seen.bars == bars,
           tick - seen.tick < 5 { return }
        occlusionSeen = (ids, bars, mouseDown, tick)
        let (stack, have) = Screens.windowStack()
        var onScreen: [(bar: TabBar, depth: Int)] = []
        for g in groups {
            let own = Set(g.shownWIDs)
            guard g.bar.isVisible, let depth = stack.firstIndex(where: { own.contains($0.id) }) else {
                g.bar.setOccluded(false)
                continue
            }
            // Where the tabs are (the panel, which also reaches over the window's corners), against the
            // windows in front of the group's own. The group's apps' windows don't count (mid-switch the new
            // tab's window is on top before refresh knows it's the one showing).
            let mine = Set(g.members.compactMap { Apps.running($0)?.processIdentifier })
            let inFront = stack[..<depth].filter { !own.contains($0.id) && !mine.contains($0.pid) }.map(\.frame)
            let covered = Geometry.isCovered(Screens.flip(g.bar.frame), by: inFront)
            g.bar.setOccluded(covered)
            if !covered { onScreen.append((g.bar, depth)) }
        }
        // The bars all float at the same level, so among themselves they'd stack in whatever order they were
        // last brought forward. Stack them like their windows: the group whose window is in front, in front.
        let want = onScreen.sorted { $0.depth < $1.depth }.map(\.bar)
        let actual = want.sorted { (have.firstIndex(of: CGWindowID($0.windowNumber)) ?? .max) < (have.firstIndex(of: CGWindowID($1.windowNumber)) ?? .max) }
        guard want.count > 1, actual != want else { return }
        for k in 1..<want.count { want[k].order(.below, relativeTo: want[k - 1].windowNumber) }
    }

    @objc func spaceChanged() {
        refreshAll()
        after(Timing.spaceSettle) { self.refreshAll() }
    }

    func window(_ g: TabGroup, _ bid: String, pid: pid_t) -> AXUIElement? { windowFrame(g, bid, pid: pid)?.window }

    /// The tab's window and its frame. Every Accessibility call is a round trip to the app, so the window
    /// last found is reused: its frame read failing means it's gone. Whether it's still a usable window (not
    /// minimized, still a standard window) costs three more calls, so that's checked once a second; closing
    /// and minimizing the window on screen are caught at once by its WindowWatch.
    func windowFrame(_ g: TabGroup, _ bid: String, pid: pid_t) -> (window: AXUIElement, frame: CGRect)? {
        if let w = g.windows[bid], tick % 5 == 0 ? AX.isUsable(w) : true, let f = AX.frame(w) { return (w, f) }
        let w = AX.mainWindow(pid: pid)
        g.windows[bid] = w
        return w.flatMap { w in AX.frame(w).map { (w, $0) } }
    }

    // MARK: Refresh

    func refresh(_ g: TabGroup) {
        let settled = Date() > suppressUntil
        // Self-heal: if the "active" tab is hidden/closed but another app in the group is showing,
        // treat the showing one as active so its bar appears.
        if settled, Apps.running(g.activeBid)?.isHidden ?? true,
           let visible = g.members.firstIndex(where: { $0 != g.activeBid && Apps.running($0)?.isHidden == false }) {
            g.active = visible
        }
        g.bar.update(g)
        // Switching to this tab, and its app isn't up yet: macOS can take a moment to activate it after a
        // ⌘J/⌘K (unlike a click, a hotkey doesn't let Huddle activate another app at once). The tabs stay
        // where they are meanwhile; hiding them showed whatever was behind (another group's tabs).
        let arriving = !settled && switchTarget != nil && switchTarget == g.activeBid
        guard let bid = g.activeBid, let app = Apps.running(bid), !app.isHidden else {
            if !arriving { g.bar.hide() }
            return
        }
        // A side of the split closed or reopened some other way (e.g. from the Dock): lay the windows out
        // again, as a pair or with the side you're on at full size.
        if settled, g.split?.contains(bid) == true, g.available(bid), g.pairShown != g.isSplitShowing, NSEvent.pressedMouseButtons == 0 {
            switchTo(g, g.active, activate: false)
            return
        }
        guard let (w, f0) = windowFrame(g, bid, pid: app.processIdentifier),
              let wid = AX.windowID(w), !AX.bool(w, "AXFullScreen"), let space = Spaces.of(Int(wid))
        else {
            if !arriving { g.bar.hide() }
            handleMissingWindow(g, app)
            return
        }
        var f = f0
        g.windowlessSince = nil
        if g.windowless.remove(bid) != nil { g.bar.update(g) }
        g.activeWID = wid
        let pair = g.isSplitShowing
        if settled {
            // Fallback for apps that don't send move/resize notifications: fix it up after the
            // mouse is released (at most once a second).
            let fixed = Screens.clampBelowBar(f, previous: g.slot(bid), room: g.room)
            if fixed != f, NSEvent.pressedMouseButtons == 0, Date().timeIntervalSince(g.lastFrameFix) > Timing.frameFixInterval {
                g.lastFrameFix = Date()
                AX.setFrame(w, fixed)
                f = AX.frame(w) ?? f
            }
            // A side of a split covers only part of the group frame, so it doesn't define it.
            if !pair, f != g.frame { g.frame = f }
        }
        // The other side of a showing split: the bar spans both windows.
        var area = f
        var wids = [wid]
        var watched = [bid: (w, app.processIdentifier)]
        var onScreen = [bid: f]
        if pair, let p = g.partner(of: bid), let pa = Apps.running(p), !pa.isHidden,
           let (pw, pf) = windowFrame(g, p, pid: pa.processIdentifier), let pwid = AX.windowID(pw) {
            // The other side went full screen (onto its own Space): no bar until it's back in its slot.
            if AX.bool(pw, "AXFullScreen") { g.bar.hide(); return }
            area = f.union(pf)
            wids.append(pwid)
            watched[p] = (pw, pa.processIdentifier)
            onScreen[p] = pf
            // Fallback for apps that don't send move/resize notifications: if a side isn't in its slot
            // once the mouse is up, fit the pair together (at most once a second).
            if settled, NSEvent.pressedMouseButtons == 0, !g.dragging, Date().timeIntervalSince(g.lastFrameFix) > Timing.frameFixInterval,
               f != g.slot(bid) || pf != g.slot(p) {
                g.lastFrameFix = Date()
                scheduleReconcile(g)
            }
        }
        watch(g, watched)
        g.onScreen = onScreen
        if g.placement.isSide { updateTitles(g, watched.keys.filter { g.titles[$0] == nil }) }
        g.shownWIDs = wids
        let bar = g.bar
        // Position from the Accessibility frame. The window server's live frame is only used just
        // after a drag, when AX can lag. During a Space switch the live frame includes the slide
        // offset, which macOS also applies to the bar (it's on the same Space), so following it made
        // the bar trail behind the window and pop in at the end.
        let live = Date() < g.liveUntil ? Self.liveUnion(wids) : nil
        if sidebarHeld(g) { return }           // the sidebar may be following the window's edge (trackDrags)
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
        let frames = wids.compactMap(Screens.liveBounds)
        guard let first = frames.first, frames.count == wids.count else { return nil }
        return frames.dropFirst().reduce(first) { $0.union($1) }
    }

    /// The active tab's app is running but has no window to show.
    func handleMissingWindow(_ g: TabGroup, _ app: NSRunningApplication) {
        guard Date() > suppressUntil, Date() > g.placingUntil, NSEvent.pressedMouseButtons == 0,
              let bid = app.bundleIdentifier else { return }
        // Apps that just launched take a moment to open their first window.
        if let launched = app.launchDate, Date().timeIntervalSince(launched) < Timing.launchGrace { return }
        if AX.hasAnyWindow(pid: app.processIdentifier) { g.windowlessSince = nil; return }  // minimized, full screen…
        guard let since = g.windowlessSince else { g.windowlessSince = Date(); return }
        guard Date().timeIntervalSince(since) > Timing.windowlessGrace else { return }
        g.windowlessSince = nil
        g.windowless.insert(bid)
        // Like closing a browser tab: show the nearest app in the group that still has a window.
        if let next = nextAfterClosing(g, g.active) { switchTo(g, next, activate: app.isActive) } else { g.bar.update(g) }
    }

    /// Where to go when tab `i` closes: the other side of its split if it can show, else the nearest tab.
    func nextAfterClosing(_ g: TabGroup, _ i: Int) -> Int? {
        if g.members.indices.contains(i), let p = g.partner(of: g.members[i]), let pi = g.members.firstIndex(of: p), g.available(p) { return pi }
        return nearestTab(g, to: i)
    }

    /// The closest tab to `i` whose app is open and has a window.
    func nearestTab(_ g: TabGroup, to i: Int) -> Int? {
        g.members.indices
            .filter { $0 != i && Apps.running(g.members[$0]) != nil && !g.windowless.contains(g.members[$0]) }
            .min { abs($0 - i) < abs($1 - i) }
    }

    /// Marks which running members have no window at all (shown as dimmed "reopen" tabs).
    func updateWindowless() {
        for g in groups {
            var s = Set<String>()
            for bid in g.members {
                if let a = Apps.running(bid), !AX.hasAnyWindow(pid: a.processIdentifier) { s.insert(bid) }
            }
            if s != g.windowless { g.windowless = s; g.bar.update(g) }
        }
    }

    /// Keeps hidden members' windows at the group's size, so switching tabs is just show/hide.
    func syncHiddenFrames() {
        guard trusted, NSEvent.pressedMouseButtons == 0, Date() > suppressUntil else { return }
        for g in groups {
            guard let f = g.frame, f != g.syncedFrame else { continue }
            let shown = g.shownMembers
            for bid in g.members where !shown.contains(bid) {
                // A side of the split goes to its half, everything else to the whole frame.
                guard let a = Apps.running(bid), a.isHidden, let w = hiddenWindow(g, bid, a) else { continue }
                if !setSlot(g, bid, w) { splitRefused(g); setSlot(g, bid, w) }
            }
            g.syncedFrame = f
        }
    }

    // MARK: App events

    @objc func appActivated(_ n: Notification) {
        guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bid = app.bundleIdentifier, bid != me else { return }
        if let g = group(containing: bid), let i = g.members.firstIndex(of: bid) {
            let switching = Date() < suppressUntil
            if g.opening == bid {
                // Being opened for its tab: waitForWindow switches to it once its window exists.
            } else if switching, let t = switchTarget, t != bid, g.members.contains(t) {
                // Side effect of hiding the old tab; ignore.
            } else if i != g.active, g.isSplitShowing, let cur = g.activeBid, g.partner(of: cur) == bid {
                // You clicked the other side's window: only the focus moves, nothing hides.
                g.active = i
                g.bar.update(g)
                save()
            } else if i != g.active {
                // ⌘Tab / Dock click on another app in the group → switch to its tab (both sides, for a split).
                switchTo(g, i, activate: false)
            } else if !switching {
                // Active tab came forward (e.g. just launched or reopened): make sure it's in place.
                let shown = g.shownMembers
                let othersVisible = g.members.contains { !shown.contains($0) && Apps.running($0)?.isHidden == false }
                let w = AX.mainWindow(pid: app.processIdentifier)
                let slot = g.slot(bid)
                if othersVisible || w == nil || (slot != nil && w.flatMap(AX.frame) != slot) {
                    place(g, app, previous: i, attempts: 15, activate: false)
                } else if g.isSplitShowing, let p = g.partner(of: bid), lastFront.map(shown.contains) != true,
                          let pa = Apps.running(p), !pa.isHidden, let pw = window(g, p, pid: pa.processIdentifier) {
                    // Back from another app: activating this side only raised its own windows. Raise the
                    // other side too, so it isn't left under that app's windows.
                    AXUIElementPerformAction(pw, kAXRaiseAction as CFString)
                    after(Timing.raisePartnerDelay) {
                        if !app.isActive, g.activeBid == bid { app.activate() }
                    }
                }
            }
        }
        lastFront = bid
        if let g = group(containing: bid) { lastGroup = g.id }
        updateHotKeys()
        refreshAll()
    }

    /// ⌘H on a side of the split that's showing hides the other side too: the pair hides as a unit.
    @objc func appHidden(_ n: Notification) {
        if let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, let bid = app.bundleIdentifier {
            for g in groups where g.isSplitShowing && g.shownMembers.contains(bid) {
                if let p = g.partner(of: bid), let pa = Apps.running(p), !pa.isHidden { pa.hide() }
            }
        }
        refreshAll()
    }

    /// A grouped app opened in the background (e.g. at login): tuck its window into the group.
    @objc func appLaunched(_ n: Notification) {
        guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bid = app.bundleIdentifier, let g = group(containing: bid), g.activeBid != bid else { return }
        after(Timing.tuckInDelay) { self.tuckIn(g, app, attempts: 20) }
    }

    func tuckIn(_ g: TabGroup, _ app: NSRunningApplication, attempts: Int) {
        guard let bid = app.bundleIdentifier, !app.isTerminated, groups.contains(where: { $0 === g }),
              g.activeBid != bid, g.opening != bid,     // being opened for its tab: waitForWindow handles it
              !app.isActive else { return }   // if it came forward, it's the active tab now
        if let w = AX.mainWindow(pid: app.processIdentifier) {
            if let f = g.slot(bid) { AX.setFrame(w, f) }
            // The other side of the split that's showing stays on screen, next to its partner.
            if Apps.running(g.activeBid) != nil, !g.shownMembers.contains(bid) { app.hide() }
            refreshAll()
        } else if attempts > 0 {
            after(Timing.tuckInRetry) { self.tuckIn(g, app, attempts: attempts - 1) }
        }
    }

    @objc func appTerminated(_ n: Notification) {
        guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bid = app.bundleIdentifier else { return }
        for g in groups where g.members.contains(bid) {
            g.windows[bid] = nil
            g.windowless.remove(bid)
            // A side quit: the split waits for it, and the other side fills the frame meanwhile.
            if let p = g.partner(of: bid) {
                g.syncedFrame = nil
                let wasOnScreen = g.activeBid == bid || (g.pairShown && g.activeBid == p)
                if wasOnScreen, let pi = g.members.firstIndex(of: p), g.available(p) {
                    switchTo(g, pi, activate: false)
                    continue
                }
            }
            if g.activeBid == bid,
               let next = g.members.indices.first(where: { g.members[$0] != bid && Apps.running(g.members[$0]) != nil }) {
                switchTo(g, next, activate: false)
            }
        }
        refreshAll()
    }

    // MARK: Persistence

    func save() {
        let saved = groups.map {
            SavedGroup(title: $0.title, id: $0.id, members: $0.members, active: $0.active, frame: $0.frame,
                       split: $0.split.map { [$0.left, $0.right] }, ratio: $0.split.map { Double($0.ratio) },
                       placement: $0.placement == .top ? nil : $0.placement.rawValue, sidebarWidth: Double($0.sidebarWidth),
                       symbol: $0.symbol)
        }
        guard let data = try? JSONEncoder().encode(saved), data != lastSaved else { return }
        UserDefaults.standard.set(data, forKey: "groups")
        lastSaved = data
    }

    func load() {
        guard let data = UserDefaults.standard.data(forKey: "groups"),
              let saved = try? JSONDecoder().decode([SavedGroup].self, from: data) else { return }
        lastSaved = data
        groups = saved.filter { $0.members.count >= 2 }.map {
            let g = TabGroup(id: $0.id, members: $0.members, active: min(max(0, $0.active), $0.members.count - 1), frame: nil)
            g.title = $0.title
            g.symbol = $0.symbol
            g.placement = $0.placement.flatMap(TabPlacement.init) ?? .top
            if let w = $0.sidebarWidth { g.sidebarWidth = Geometry.snapWidth(CGFloat(w)) }
            // Saved under a shorter tab bar (or none, or a narrower sidebar), the frame may reach into
            // the tabs' space.
            g.frame = $0.frame.map { Screens.clampBelowBar($0, previous: nil, room: g.room) }
            if let s = $0.split, s.count == 2 {
                g.split = Split(left: s[0], right: s[1], ratio: CGFloat(min(max($0.ratio ?? 0.5, 0.1), 0.9)))
                g.validateSplit()
            }
            return g
        }
    }
}

// MARK: - App entry

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) { Huddle.shared.start() }
    func applicationWillTerminate(_ notification: Notification) { Huddle.shared.stop() }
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
