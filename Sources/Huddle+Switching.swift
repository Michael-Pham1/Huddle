import AppKit
import QuartzCore
import ApplicationServices
import Carbon.HIToolbox
import ServiceManagement
import UniformTypeIdentifiers

extension Huddle {
    // MARK: Switching tabs

    func switchTo(_ g: TabGroup, _ index: Int, activate: Bool) {
        guard g.members.indices.contains(index) else { return }
        if g.opening != nil { g.opening = nil; g.openFocus = nil; g.bar.update(g) }   // a new switch cancels a pending open
        let bid = g.members[index]
        func ready(_ a: NSRunningApplication?) -> Bool { a.map { !isLaunching($0) && hasWindow($0) } ?? false }
        // The other side of the split that's showing is already on screen: only the focus moves.
        if index != g.active, g.isSplitShowing, let cur = g.activeBid, g.partner(of: cur) == bid,
           let app = Apps.running(bid), !app.isHidden, ready(app) {
            focusSide(g, index, app, activate: activate)
            return
        }
        if let app = Apps.running(bid), ready(app) {
            show(g, index, app, activate: activate)
        } else {
            open(g, index, activate: activate, focus: bid)
        }
    }

    /// Moves the focus to the other side of the showing split. Nothing hides or moves.
    func focusSide(_ g: TabGroup, _ index: Int, _ app: NSRunningApplication, activate: Bool) {
        let bid = g.members[index]
        g.active = index
        suppressUntil = Date().addingTimeInterval(Timing.focusSettle)
        switchTarget = bid
        g.pairShown = g.isSplitShowing
        g.bar.update(g)
        if activate {
            app.activate()
            if let w = window(g, bid, pid: app.processIdentifier) { AX.focus(w, pid: app.processIdentifier) }
        }
        refreshAll()
        save()
    }

    /// A hidden member's window to resize: the one its tab last showed, else its biggest-looking one
    /// (never a small panel or dialog).
    func hiddenWindow(_ g: TabGroup, _ bid: String, _ a: NSRunningApplication) -> AXUIElement? {
        if let w = g.windows[bid], AX.frame(w) != nil { return w }
        if let any = AX.anyWindow(pid: a.processIdentifier), let af = AX.frame(any), af.width >= 400, af.height >= 300 { return any }
        return nil
    }

    /// Shows a tab whose app is open with a window: unhide it (and the other side, for a split), put it
    /// in the frame, hide the others.
    func show(_ g: TabGroup, _ index: Int, _ app: NSRunningApplication, activate: Bool) {
        let previous = g.active
        let wasDocked = g.placement.isSide && !g.autoHides
        // Work out the group's Space before anything changes (from the window it's showing now).
        let home = activate ? space(of: g) : nil
        g.active = index
        g.revealUntil = Date().addingTimeInterval(Timing.switchFlash)    // auto-hide: flash the bar so you see the switch
        let bid = g.members[index]
        suppressUntil = Date().addingTimeInterval(Timing.switchSettle)
        switchTarget = bid
        animateSplitChange(g)
        g.pairShown = g.isSplitShowing
        if wasDocked && g.isSplitShowing {
            g.holdDock = true
            // In case the pair never finishes showing.
            after(Timing.holdDockLimit) { if g.holdDock { g.holdDock = false; self.refreshAll() } }
        }
        g.bar.update(g)
        for b in g.shownMembers {
            guard let a = Apps.running(b) else { continue }
            if let home { bring(a, g, to: home) }
            if a.isHidden {
                // Into its slot while still hidden, so it appears at the right size.
                if let w = hiddenWindow(g, b, a), !setSlot(g, b, w) { splitRefused(g) }
                a.unhide()
            }
        }
        place(g, app, previous: previous, attempts: 15, activate: activate)
        save()
    }

    /// Covers a change to or from a split with the curtain's animation (see SplitCurtain). Only when a pair
    /// is involved (before or after), the group is on the Space you're looking at, and something moves.
    func animateSplitChange(_ g: TabGroup) {
        // What was on screen. An app that just quit still counts: its card slides away.
        let before = g.onScreen.filter { Apps.running($0.key).map { !$0.isHidden } ?? true }
        var after: [String: CGRect] = [:]
        for b in g.shownMembers { if let r = g.slot(b) { after[b] = r } }
        guard before.count == 2 || after.count == 2, !before.isEmpty, !after.isEmpty,
              space(of: g) == Spaces.active, before != after else { return }
        SplitCurtain.shared.play(before: before, after: after)
    }

    // MARK: Opening an app that isn't open (or has no window)

    func isLaunching(_ app: NSRunningApplication) -> Bool {
        app.launchDate.map { Date().timeIntervalSince($0) < Timing.launchGrace } ?? false
    }

    /// Whether the app has a window anywhere. (AX can miss a window on another Space, so the window
    /// server gets a say too.)
    func hasWindow(_ app: NSRunningApplication) -> Bool {
        AX.hasAnyWindow(pid: app.processIdentifier) || !Spaces.ofApp(app.processIdentifier).isEmpty
    }

    /// The app's real window: main or not, at least 400×300 (so never a splash screen or panel).
    func bigWindow(_ app: NSRunningApplication) -> AXUIElement? {
        let pid = app.processIdentifier
        for w in [AX.mainWindow(pid: pid), AX.anyWindow(pid: pid)].compactMap({ $0 }) {
            if let f = AX.frame(w), f.width >= 400, f.height >= 300 { return w }
        }
        return nil
    }

    /// Opens a tab's app in the background (or asks it for a window, like clicking its Dock icon) and
    /// switches to it once its window exists. Until then the current tab stays on screen and the tab
    /// shows a spinner. Switching straight away made the bar vanish and jump between tabs while the
    /// app started up.
    func open(_ g: TabGroup, _ index: Int, activate: Bool, focus: String) {
        let bid = g.members[index]
        let app = Apps.running(bid)
        g.opening = bid
        g.openFocus = focus
        g.bar.update(g)
        // An app that's still starting up (e.g. opened from the Dock) makes its own window.
        if app.map(isLaunching) != true { request(bid, visibly: false) }
        waitForWindow(g, bid, activate: activate, since: Date(), retried: false)
    }

    /// Launches the app, or sends a running one a "reopen" (what a Dock click does, which makes most
    /// apps open their main window). In the background it launches hidden, so its window can be put
    /// in the group's frame before you see it.
    func request(_ bid: String, visibly: Bool) {
        let running = Apps.running(bid)
        guard let url = running?.bundleURL ?? Apps.url(bid) else { return }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = visibly
        cfg.hides = !visibly && running == nil
        NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, _ in }
    }

    func waitForWindow(_ g: TabGroup, _ bid: String, activate: Bool, since start: Date, retried: Bool) {
        guard g.opening == bid, groups.contains(where: { $0 === g }) else { return }     // cancelled
        let app = Apps.running(bid)
        if let app, let w = bigWindow(app) {
            g.opening = nil
            g.windows[bid] = w
            g.windowless.remove(bid)
            if let f = g.slot(bid), AX.frame(w) != f { AX.setFrame(w, f) }     // usually while it's still hidden
            // The tab that was clicked. For a split it can be the other side, which may need opening too.
            let focus = g.openFocus ?? bid
            g.openFocus = nil
            guard let fi = g.members.firstIndex(of: focus) else { return }
            if focus != bid {
                guard let fapp = Apps.running(focus), bigWindow(fapp) != nil else {
                    open(g, fi, activate: activate, focus: focus)
                    return
                }
                show(g, fi, fapp, activate: activate)
            } else {
                show(g, fi, app, activate: activate)
            }
            return
        }
        let waited = Date().timeIntervalSince(start)
        // Some apps don't make a window while hidden. If nothing shows up, ask again in the open.
        var retried = retried
        if !retried, waited > (app.map(isLaunching) == true ? Timing.openRetryLaunching : Timing.openRetryRunning) {
            retried = true
            request(bid, visibly: true)
        }
        guard waited < Timing.openGiveUp else { g.opening = nil; g.openFocus = nil; g.bar.update(g); return }    // give up; the tab stays dim
        after(Timing.openPoll) {
            self.waitForWindow(g, bid, activate: activate, since: start, retried: retried)
        }
    }

    /// The Space a group is on: where its current tab's window is, else the Space you're looking at.
    func space(of g: TabGroup) -> UInt64 {
        if let wid = g.activeWID, let s = Spaces.of(Int(wid)) { return s }
        return Spaces.active
    }

    /// If the tab's window is on another Space, moves the app's windows onto the group's Space before
    /// it's shown. Otherwise macOS would jump to that Space. Only done when you switch tabs yourself
    /// (click, ⌘J/⌘K, menus): after a ⌘Tab, macOS has already taken you to the app's Space.
    func bring(_ app: NSRunningApplication, _ g: TabGroup, to space: UInt64) {
        let pid = app.processIdentifier
        // Usually the window this tab showed last is known (hidden apps' windows are visible to AX).
        if let bid = app.bundleIdentifier, let w = g.windows[bid], let wid = AX.windowID(w), let s = Spaces.of(Int(wid)) {
            if s != space { Spaces.moveApp(pid, to: space) }
            return
        }
        let spaces = Spaces.ofApp(pid)
        if !spaces.isEmpty && !spaces.contains(space) { Spaces.moveApp(pid, to: space) }
    }

    func place(_ g: TabGroup, _ app: NSRunningApplication, previous: Int, attempts: Int, activate: Bool) {
        guard let bid = app.bundleIdentifier, g.activeBid == bid else { return }
        let pid = app.processIdentifier
        // Every app on screen for this tab: just this one, or both sides of a split.
        let shown = g.shownMembers
        var wins: [String: AXUIElement] = [:]
        for b in shown { if let a = Apps.running(b), let w = AX.mainWindow(pid: a.processIdentifier) { wins[b] = w } }
        if let w = wins[bid], wins.count == shown.count {
            for (b, bw) in wins { g.windows[b] = bw; g.windowless.remove(b) }
            if g.frame == nil, let f = AX.frame(w) { g.frame = Screens.roomForBar(f, g.room) }
            // Usually already in place. A side that won't get as narrow as its slot teaches us its minimum
            // width: move the divider (or end the split if the two can't fit) and place them again.
            if !wins.allSatisfy({ setSlot(g, $0.key, $0.value) }) {
                splitRefused(g)
                for (b, bw) in wins where g.shownMembers.contains(b) { setSlot(g, b, bw) }
            }
            // Activating an app only brings its own windows forward. Raise the other side too, so it
            // isn't left under some other app's window.
            let focusing = activate || app.isActive
            if focusing { for (b, bw) in wins where b != bid { AXUIElementPerformAction(bw, kAXRaiseAction as CFString) } }
            if activate { app.activate(); AX.focus(w, pid: pid) }
            // Hide the old tab only now that every side is in place, so the desktop never shows through.
            hideOthers(g, except: Set(g.shownMembers), focus: focusing ? app : nil)
        } else if attempts > 0 {
            g.placingUntil = Date().addingTimeInterval(Timing.placingGrace)
            if attempts == 15 {
                // Running but no window (e.g. you closed it): "reopen" it like clicking its Dock icon.
                for b in shown where wins[b] == nil {
                    guard let url = Apps.running(b)?.bundleURL else { continue }
                    let cfg = NSWorkspace.OpenConfiguration()
                    cfg.activates = activate && b == bid
                    NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, _ in }
                }
            }
            after(Timing.placeRetry) {
                self.place(g, app, previous: previous, attempts: attempts - 1, activate: activate)
            }
        } else if previous != g.active, g.members.indices.contains(previous) {
            g.active = previous   // the app never showed a window; stay on the old tab
            refreshAll()
        }
    }

    func hideOthers(_ g: TabGroup, except shown: Set<String>, focus app: NSRunningApplication?) {
        after(Timing.hideOthersDelay) {
            for other in g.members where !shown.contains(other) {
                self.whenCovered.removeValue(forKey: other)?()     // close its window / quit it, now that it's covered
                if let a = Apps.running(other), !a.isHidden { a.hide() }
            }
            g.holdDock = false          // the pair is in place: the sidebar can float over it now
            SplitCurtain.shared.windowsInPlace()
            if let app, !app.isActive {
                app.activate()
                AXUIElementSetAttributeValue(AXUIElementCreateApplication(app.processIdentifier),
                                             kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            }
            self.refreshAll()
        }
    }

    // MARK: Tab buttons (quit, close window)


    /// Runs `action` on a tab's app. If it's the tab you're on, the nearest tab is shown first.
    func whenSwitchedAway(from bid: String, in g: TabGroup, _ action: @escaping () -> Void) {
        // A side of the split: it counts as closed from now on, so the split waits for it. If it's on
        // screen, the other side grows over it to full size first, and the action runs behind it.
        if let p = g.partner(of: bid) {
            let shownSide = g.isSplitShowing
            g.windowless.insert(bid)
            g.syncedFrame = nil
            if shownSide, let pi = g.members.firstIndex(of: p) {
                whenCovered[bid] = action
                switchTo(g, pi, activate: true)
                after(Timing.coveredFallback) { self.whenCovered.removeValue(forKey: bid)?() }
                return
            }
        }
        guard g.activeBid == bid, let i = g.members.firstIndex(of: bid), let next = nextAfterClosing(g, i) else {
            action()
            return
        }
        whenCovered[bid] = action
        switchTo(g, next, activate: true)
        // If the switch never completes (the other app never shows a window), do it anyway.
        after(Timing.coveredFallback) { self.whenCovered.removeValue(forKey: bid)?() }
    }

    /// Closes the tab's window, like its red button. The app keeps running and the tab dims
    /// (click it to reopen the window).
    func closeWindow(_ bid: String, in g: TabGroup) {
        guard let app = Apps.running(bid) else { return }
        let pid = app.processIdentifier
        // The window this tab shows; otherwise the app's main window. Never a small panel.
        var w = g.windows[bid].flatMap { AX.frame($0) != nil ? $0 : nil }
        if w == nil, let any = AX.mainWindow(pid: pid) ?? AX.anyWindow(pid: pid), let f = AX.frame(any),
           f.width >= 400, f.height >= 300 { w = any }
        guard let w, AX.element(w, kAXCloseButtonAttribute) != nil else { NSSound.beep(); return }
        whenSwitchedAway(from: bid, in: g) {
            AX.close(w)
            after(Timing.dimAfterClose) { self.updateWindowless() }   // dim the tab
        }
    }

    /// Quits the tab's app (like ⌘Q). It stays in the group as a dimmed tab; click it to open it again.
    func quit(_ bid: String, in g: TabGroup) {
        guard let app = Apps.running(bid) else { return }
        whenSwitchedAway(from: bid, in: g) { app.terminate() }
    }

    /// Goes to a group: its current tab, on its own Space.
    func goTo(_ g: TabGroup) {
        lastGroup = g.id
        switchTo(g, g.active, activate: true)
    }

    /// ⌘⇧J / ⌘⇧K: the previous or next group, in the menu's order. From an app outside every group, the
    /// first press goes back to the group you used last.
    func cycleGroup(_ step: Int) {
        guard trusted, !groups.isEmpty else { return }
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        if let cur = front.flatMap({ group(containing: $0) }), let i = groups.firstIndex(where: { $0 === cur }) {
            let n = groups.count
            goTo(groups[((i + step) % n + n) % n])
        } else {
            goTo(groups.first { $0.id == lastGroup } ?? groups[0])
        }
    }

    func cycle(_ step: Int) {
        guard let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
              let g = group(containing: front), g.members.count > 1 else { return }
        let n = g.members.count
        switchTo(g, ((g.active + step) % n + n) % n, activate: true)
    }
}
