import AppKit
import QuartzCore
import ApplicationServices
import Carbon.HIToolbox
import ServiceManagement
import UniformTypeIdentifiers

extension Huddle {
    // MARK: Live window tracking

    /// Subscribes to the group's on-screen windows (the active tab's, plus the other side of a showing
    /// split): moved or resized (keep the bar on them), and closed or minimized (react now instead of on
    /// the next refresh). Windows that left the screen are dropped.
    func watch(_ g: TabGroup, _ wins: [String: (AXUIElement, pid_t)]) {
        for (bid, old) in g.watches where wins[bid].map({ !CFEqual($0.0, old.window) }) ?? true {
            old.stop()
            g.watches[bid] = nil
        }
        for (bid, (w, pid)) in wins where g.watches[bid] == nil {
            g.watches[bid] = WindowWatch(g, bid: bid, window: w, pid: pid)
        }
    }

    /// An on-screen window was just closed (e.g. ⌘W or its red button) or minimized. If the app has no
    /// window left, switch to the nearest tab right away, like closing a browser tab. The refresh loop
    /// would get there too, but only after a visible gap.
    func windowGone(_ g: TabGroup, _ watch: WindowWatch, minimized: Bool) {
        let bid = watch.bid                 // whose window it was, as of the notification
        // Let the app finish closing the window before asking it what's left.
        after(Timing.windowGoneDelay) { [self] in
            guard groups.contains(where: { $0 === g }), g.watches[bid] === watch, g.shownMembers.contains(bid),
                  let app = Apps.running(bid), !app.isHidden else { return }
            watch.stop()
            g.watches[bid] = nil
            if let w = g.windows[bid], !AX.isUsable(w) { g.windows[bid] = nil }
            // Mid-switch, or just launched (splash screens come and go): the normal refresh handles it.
            guard Date() > suppressUntil, Date() > g.placingUntil, !isLaunching(app) else { refreshAll(); return }
            let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            let wasFront = front.map { $0 == bid || g.shownMembers.contains($0) } ?? false
            // Minimizing a side of the split ends the split, and the other side fills the frame.
            if minimized, g.isSplitShowing, AX.mainWindow(pid: app.processIdentifier) == nil,
               let p = g.partner(of: bid), let pi = g.members.firstIndex(of: p) {
                g.split = nil
                g.syncedFrame = nil
                save()
                switchTo(g, pi, activate: wasFront)
                return
            }
            // The app has another window (or the one minimized): the normal refresh handles it.
            guard !AX.hasAnyWindow(pid: app.processIdentifier) else { refreshAll(); return }
            g.windowlessSince = nil
            g.windowless.insert(bid)
            // A side of the split: the other side shows alone at full size until this one reopens. If it was
            // the side you weren't focused on, the tab you're on stays, now at full size.
            let next = bid == g.activeBid ? nextAfterClosing(g, g.active) : g.active
            if let next { switchTo(g, next, activate: wasFront) } else { refreshAll() }
        }
    }

    /// Called the instant an on-screen window moves or resizes.
    func windowChanged(_ g: TabGroup, _ bid: String) {
        guard groups.contains(where: { $0 === g }), Date() > suppressUntil,
              g.shownMembers.contains(bid), let w = g.watches[bid]?.window, var f = AX.frame(w) else { return }
        // The sidebar is following the window's edge (trackDrags); nothing moves until mouse-up.
        if g.resizingSidebar { return }
        // Don't let the window's top edge go into the tab bar's space. A sidebar's space is left alone
        // while the mouse is down: a window dragged into it squeezes the sidebar on mouse-up instead
        // (see sidebarDragEnded).
        var room = g.room
        if g.placement.isSide, NSEvent.pressedMouseButtons != 0 { room.left = 0; room.right = 0 }
        let clamped = Screens.clampBelowBar(f, previous: g.slot(bid), room: room)
        if clamped != f {
            AX.setFrame(w, clamped)
            f = AX.frame(w) ?? clamped
        }
        if g.isSplitShowing {
            // While the mouse is down the other side stays put (the bar is hidden meanwhile; see
            // trackDrags, which fits the pair together on mouse-up). Otherwise it's keyboard tiling or an
            // app moving itself: fit the pair together once it settles.
            if NSEvent.pressedMouseButtons == 0 { scheduleReconcile(g) }
            return
        }
        guard bid == g.activeBid else { return }
        // A docked sidebar while the mouse is down: this may be the first moment of dragging the window's
        // edge, before trackDrags has recognised it. Following the window here pushed the sidebar off the
        // screen's edge until mouse-up. trackDrags and mouse-up (sidebarDragEnded) handle it instead.
        if sidebarHeld(g) { return }
        g.frame = f
        if g.bar.isVisible {
            let live = clamped == f && Date() < g.liveUntil ? g.activeWID.flatMap(Screens.liveBounds) : nil
            g.bar.position(for: live ?? f, g)
        }
    }

    /// Re-fits the split after one side moved or was resized, once things are quiet for 0.12 s. Our own
    /// frame changes send notifications too; they end up here and find nothing to do.
    func scheduleReconcile(_ g: TabGroup) {
        g.reconcileWork?.cancel()
        let work = DispatchWorkItem { [weak g] in if let g { Huddle.shared.reconcile(g) } }
        g.reconcileWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Timing.reconcileDebounce, execute: work)
    }

    /// Fits the split's two windows back together after one of them (P) moved or was resized:
    /// - P moved: the whole group frame moves with it, and the other side follows.
    /// - P was resized: the group's top and height come from P, its outer edge sets the group's edge on
    ///   that side, and its inner edge is the new divider. The other side fills the rest.
    /// Neither side gets narrower than its app allows. When both sides are in their slots, nothing happens.
    func reconcile(_ g: TabGroup) {
        g.reconcileWork?.cancel()
        g.reconcileWork = nil
        guard groups.contains(where: { $0 === g }), g.isSplitShowing, let s = g.split, let old = g.pairArea,
              NSEvent.pressedMouseButtons == 0, Date() > suppressUntil else { return }
        var wins: [String: AXUIElement] = [:], frames: [String: CGRect] = [:]
        for b in [s.left, s.right] {
            // Full screen (green button) or minimized: leave it alone until it's back.
            guard let a = Apps.running(b), !a.isHidden, let w = window(g, b, pid: a.processIdentifier),
                  let f = AX.frame(w), !AX.bool(w, "AXFullScreen") else { return }
            wins[b] = w
            frames[b] = f
        }
        func near(_ a: CGRect, _ b: CGRect) -> Bool {
            abs(a.minX - b.minX) < 1 && abs(a.minY - b.minY) < 1 && abs(a.maxX - b.maxX) < 1 && abs(a.maxY - b.maxY) < 1
        }
        let changed = [s.left, s.right].filter { b in g.slot(b).map { !near(frames[b]!, $0) } ?? false }
        guard !changed.isEmpty else { return }
        // Usually one side changed. If both did, go by the one you're focused on.
        let p = changed.count == 1 ? changed[0] : (g.activeBid.flatMap { changed.contains($0) ? $0 : nil } ?? changed[0])
        guard let pf = frames[p], let ps = g.slot(p) else { return }
        var f = old
        if abs(pf.width - ps.width) < 1 && abs(pf.height - ps.height) < 1 {
            f = old.offsetBy(dx: pf.minX - ps.minX, dy: pf.minY - ps.minY)
            f = Screens.clampBelowBar(f, previous: nil, room: g.room)
        } else {
            let divider: CGFloat
            if p == s.left {
                f = CGRect(x: pf.minX, y: pf.minY, width: old.maxX - pf.minX, height: pf.height)
                divider = pf.maxX
            } else {
                f = CGRect(x: old.minX, y: pf.minY, width: pf.maxX - old.minX, height: pf.height)
                divider = pf.minX
            }
            // An edge dragged past the other side's far edge: keep the old frame and put both back.
            if f.width >= 400 {
                g.split?.ratio = (divider - f.minX) / f.width
            } else {
                f = old
            }
            f = Screens.clampBelowBar(f, previous: old, room: g.room)
        }
        g.frame = g.frame(forPairArea: f)
        // Narrower than the two apps allow together: the dragged edge stops where they still fit (the
        // other outer edge stays put), instead of the split ending.
        widenForPair(g, keepRight: p == s.left)
        if let n = g.split { g.split?.ratio = clampedRatio(g, n) }
        layoutPair(g, wins)
        save()
        refresh(g)
    }

    /// Puts both sides of the showing split in their slots. A side that won't get as narrow as its slot
    /// moves the divider (or ends the split if the two can't fit, and the focused side fills the frame).
    func layoutPair(_ g: TabGroup, _ wins: [String: AXUIElement]) {
        guard !wins.allSatisfy({ setSlot(g, $0.key, $0.value) }) else { return }
        splitRefused(g)
        if g.isSplitShowing {
            for (b, w) in wins { setSlot(g, b, w) }
        } else {
            switchTo(g, g.active, activate: false)
        }
    }

    // MARK: Drags


    func trackDrags(mouseDown: Bool) {
        defer {
            mouseWasDown = mouseDown
            if !mouseDown { displayLink?.isPaused = true }
        }
        let frontApp = NSWorkspace.shared.frontmostApplication
        let front = frontApp?.bundleIdentifier
        if mouseDown {
            // Every window frame this frame needs, from one window-server call: the front group's on-screen
            // windows (until its drag is known), and the front app's window (until it's known to be moving).
            let tracked = groups.filter { g in front.map(g.shownMembers.contains) == true && !g.dragging && !g.resizingSidebar }
            var wanted = tracked.flatMap(\.shownWIDs)
            let probing = front != nil && front != me && mouseWasDown && dragProbed == front && !movingWindow
            if probing, let d = dragApp { wanted.append(d.wid) }
            let frames = Screens.liveBounds(wanted)
            // 1. A separate window can't stay perfectly glued to another app's window mid-drag,
            //    so a group's bar disappears while its window is moved/resized.
            for g in groups where front.map(g.shownMembers.contains) == true {
                // Resizing the sidebar follows the pointer alone (below), and a drag already noticed has
                // nothing more to learn until mouse-up: neither needs the windows' frames again.
                if g.resizingSidebar, let s0 = g.dragStart?.first {
                    followSidebarEdge(g, from: s0)
                    continue
                }
                if g.dragging { continue }
                // Each window on its own: dragging the edge between a split's two windows changes one of
                // them but not the area they cover together.
                let live = g.shownWIDs.compactMap { frames[$0] }
                guard live.count == g.shownWIDs.count, !live.isEmpty else { continue }
                if g.dragStart == nil { g.dragStart = live; g.dragMouseX = NSEvent.mouseLocation.x; continue }
                // Dragging the window's edge next to a docked sidebar resizes the sidebar: it stays on
                // screen and its rows follow the edge. (The panel doesn't move, so nothing has to stay
                // glued to the window.)
                if g.docked, live.count == 1, let s0 = g.dragStart?.first, let l = live.first,
                   Geometry.isSidebarEdgeDrag(g.placement, from: s0, to: l) {
                    g.resizingSidebar = true
                    followSidebarEdge(g, from: s0)
                    continue
                }
                if let start = g.dragStart, live != start {
                    g.dragging = true
                    g.bar.setDragHidden(true, animated: false)
                }
            }
            // 2. Dragging any window over another group's tab bar offers to add it there.
            guard let frontApp, let fb = front, fb != me else { return }
            if !mouseWasDown || dragProbed != fb {
                dragProbed = fb
                if let w = AX.mainWindow(pid: frontApp.processIdentifier), let wid = AX.windowID(w),
                   let live = Screens.liveBounds(wid) {
                    dragApp = (fb, wid, live)
                } else {
                    dragApp = nil
                }
                movingWindow = false
            } else if let d = dragApp, !movingWindow, let live = frames[d.wid],
                      live.origin != d.start.origin, live.size == d.start.size {
                movingWindow = true          // the window itself is moving (not being resized)
            }
            if movingWindow, let d = dragApp { updateDropTarget(for: d.bid) }
        } else if mouseWasDown {
            if let g = dropGroup, let d = dragApp {
                g.bar.setDropTarget(nil)
                dropGroup = nil
                add(d.bid, to: g)
            }
            dragApp = nil
            dragProbed = nil
            movingWindow = false
            for g in groups {
                let start = g.dragStart?.first
                g.dragStart = nil
                guard g.dragging || g.resizingSidebar else { continue }
                if g.isSplitShowing {
                    // One side moved or was resized: fit the other side to it first (AX can lag behind
                    // the mouse for a moment), then fade the bar back in over the pair.
                    after(Timing.reconcileAfterDrag) { [self] in
                        guard g.dragging, NSEvent.pressedMouseButtons == 0 else { return }   // a new drag began
                        g.dragging = false
                        reconcile(g)
                        refreshAll()
                        showAfterDrag(g)
                    }
                    continue
                }
                let wasHidden = g.dragging
                g.dragging = false
                g.resizingSidebar = false
                // A sidebar group: the new width (a resize, or a window moved into the sidebar's space).
                // That sets the window's frame itself, so AX is up to date and live bounds aren't needed.
                if g.placement.isSide, g.docked, let start, sidebarDragEnded(g, from: start) {
                    g.liveUntil = .distantPast
                } else {
                    g.liveUntil = Date().addingTimeInterval(Timing.liveFrameAfterDrag)     // AX can lag behind for a moment
                    if let live = Self.liveUnion(g.shownWIDs) { g.bar.position(for: live, g) }
                }
                if let b = g.activeBid { windowChanged(g, b) }   // apply the "stay below the tabs" rule to the final frame
                refreshAll()
                if wasHidden { showAfterDrag(g) }
            }
            after(Timing.resyncHiddenAfterDrag) { self.syncHiddenFrames() }
        }
    }

    /// The window's edge next to a docked sidebar is being dragged: the sidebar's width follows the pointer,
    /// not the window's reported frame. That only updates as fast as the app redraws while it's resized (fast
    /// for Messages, slow for Discord or Slack). The edge sits where it was grabbed, relative to the pointer.
    /// If the app lags behind or stops at its minimum width, the rows only reach under the window, onto glass.
    func followSidebarEdge(_ g: TabGroup, from s0: CGRect) {
        let left = g.placement == .left
        let edge = (left ? s0.minX : s0.maxX) + NSEvent.mouseLocation.x - g.dragMouseX
        let outer = left ? s0.minX - g.sidebarWidth : s0.maxX + g.sidebarWidth
        g.bar.setLiveWidth(min(sidebarMax, max(0, left ? edge - outer : outer - edge)))
    }

    /// A docked sidebar stays where it is while the mouse is down on its group (the window's edge may be
    /// dragged; see trackDrags). It's placed again on mouse-up.
    func sidebarHeld(_ g: TabGroup) -> Bool {
        g.resizingSidebar || (g.docked && g.dragStart != nil && NSEvent.pressedMouseButtons != 0)
    }

    /// Mouse-up after the window of a docked sidebar group was dragged (`s` = its frame at mouse-down):
    /// - its edge next to the sidebar was dragged: the sidebar's outer edge stays put and its width is
    ///   the gap left over;
    /// - it was moved toward the sidebar's screen edge: the sidebar squeezes into the room that's left.
    /// Below 110 pt the sidebar snaps to icons only (52 pt); past 360 pt it snaps back to 360. The window's
    /// edge moves to match. Returns true if it set the window's frame.
    func sidebarDragEnded(_ g: TabGroup, from s: CGRect) -> Bool {
        guard let bid = g.activeBid, let a = Apps.running(bid), !a.isHidden,
              let w = window(g, bid, pid: a.processIdentifier), let cur = AX.frame(w),
              let v = Screens.visibleAX(for: cur) else { return false }
        let left = g.placement == .left
        let oldW = g.sidebarWidth
        var e = cur
        let resized = abs(e.width - s.width) > 0.5 && (left ? abs(e.maxX - s.maxX) < 1 : abs(e.minX - s.minX) < 1)
        var newW: CGFloat
        if resized {
            let outer = left ? s.minX - oldW : s.maxX + oldW
            newW = Geometry.snapWidth(max(0, left ? e.minX - outer : outer - e.maxX))
            if left {
                let x = outer + newW
                e = CGRect(x: x, y: e.minY, width: e.maxX - x, height: e.height)
            } else {
                e.size.width = outer - newW - e.minX
            }
        } else {
            // Moved (or resized from another edge): the sidebar keeps its width if it still fits.
            let room = left ? e.minX - v.minX : v.maxX - e.maxX
            newW = room >= oldW ? oldW : room >= sidebarMinTitles ? sidebarMinTitles : sidebarIconsOnly
        }
        g.sidebarWidth = newW
        e = Screens.clampBelowBar(e, previous: s, room: g.room)      // e.g. squeezed past the icons-only strip
        let changed = abs(e.minX - cur.minX) > 0.5 || abs(e.width - cur.width) > 0.5 || abs(e.minY - cur.minY) > 0.5
        if changed { AX.setFrame(w, e) }
        g.frame = AX.frame(w) ?? e
        if newW != oldW { g.syncedFrame = nil; save() }
        g.bar.position(for: g.frame!, g)
        return changed || newW != oldW
    }

    func updateDropTarget(for bid: String) {
        let mouse = NSEvent.mouseLocation
        var hit: TabGroup?
        for g in groups where !g.members.contains(bid) && g.bar.isVisible && g.bar.isOnActiveSpace {
            if g.autoHides { g.revealUntil = Date().addingTimeInterval(Timing.dropTargetReveal) }   // show hidden bars as targets
            if g.bar.dropZone().contains(mouse) { hit = g; break }
        }
        guard hit !== dropGroup else { return }
        dropGroup?.bar.setDropTarget(nil)
        hit?.bar.setDropTarget(Apps.name(bid))
        dropGroup = hit
    }

    /// The bar comes back after a drag: fades in, unless it's an auto-hiding bar that's hidden anyway.
    func showAfterDrag(_ g: TabGroup) {
        let hiddenAnyway = g.autoHides && !g.revealed
        if hiddenAnyway { g.bar.setRevealed(false, animated: false) }
        g.bar.setDragHidden(false, animated: !hiddenAnyway)
    }

    // MARK: Auto-hide

    /// Shows a group's bar while the pointer touches the window's top edge (or is over the bar).
    func updateAutoHide() {
        let mouse = NSEvent.mouseLocation
        let now = Date()
        for g in groups where g.bar.isVisible && g.autoHides {
            guard let wf = Self.liveUnion(g.shownWIDs) else { continue }
            let win = Screens.flip(wf)
            // The window's top edge for a top bar, its sidebar-side edge (full height) for a sidebar.
            let edge: NSRect
            switch g.placement {
            case .top: edge = NSRect(x: win.minX, y: win.maxY - 8, width: win.width, height: 12)
            case .left: edge = NSRect(x: win.minX - 4, y: win.minY, width: 12, height: win.height)
            case .right: edge = NSRect(x: win.maxX - 8, y: win.minY, width: 12, height: win.height)
            }
            let overBar = g.revealed && g.bar.frame.insetBy(dx: -8, dy: -8).contains(mouse)
            if edge.contains(mouse) || overBar || now < g.revealUntil { g.lastHover = now }
            let want = !g.dragging && now.timeIntervalSince(g.lastHover) < Timing.revealLinger
            if want != g.revealed {
                g.revealed = want
                g.bar.setRevealed(want, animated: true)
            }
        }
    }
}
