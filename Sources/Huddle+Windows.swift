import AppKit
import QuartzCore
import ApplicationServices
import Carbon.HIToolbox
import ServiceManagement
import UniformTypeIdentifiers

extension Huddle {
    // MARK: Live window tracking

    /// Called the instant an on-screen window moves or resizes.
    func windowChanged(_ g: TabGroup, _ tab: Tab) {
        // The sidebar is following the window's edge (trackDrags); nothing moves until mouse-up.
        guard !g.resizingSidebar, groups.contains(where: { $0 === g }), Date() > suppressUntil,
              g.shownTabs.contains(tab), let w = tab.window, var f = AX.frame(w) else { return }
        // Don't let the window's top edge go into the tab bar's space. A sidebar's space is left alone
        // while the mouse is down: a window dragged into it squeezes the sidebar on mouse-up instead
        // (see sidebarDragEnded).
        var room = g.room
        if g.placement.isSide, NSEvent.pressedMouseButtons != 0 { room.left = 0; room.right = 0 }
        let clamped = Screens.clampBelowBar(f, previous: g.slot(tab), room: room)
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
        guard tab == g.activeTab else { return }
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
        var wins: [Tab: AXUIElement] = [:], frames: [Tab: CGRect] = [:]
        for t in [s.left, s.right] {
            // Full screen (green button) or minimized: leave it alone until it's back.
            guard let a = Apps.running(t.bid), !a.isHidden, let w = t.window,
                  let f = AX.frame(w), !AX.bool(w, "AXFullScreen") else { return }
            wins[t] = w
            frames[t] = f
        }
        func near(_ a: CGRect, _ b: CGRect) -> Bool {
            abs(a.minX - b.minX) < 1 && abs(a.minY - b.minY) < 1 && abs(a.maxX - b.maxX) < 1 && abs(a.maxY - b.maxY) < 1
        }
        let changed = [s.left, s.right].filter { t in g.slot(t).map { !near(frames[t]!, $0) } ?? false }
        guard !changed.isEmpty else { return }
        // Usually one side changed. If both did, go by the one you're focused on.
        let p = changed.count == 1 ? changed[0] : (g.activeTab.flatMap { changed.contains($0) ? $0 : nil } ?? changed[0])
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
        // Compute first: `g.split?.ratio = …` holds write access to `split` while the right side runs, and
        // clampedRatio reads it (via layout), which Swift's exclusivity check turns into a crash.
        if let n = g.split { let r = clampedRatio(g, n); g.split?.ratio = r }
        layoutPair(g, wins)
        g.syncedFrame = nil   // A divider move can change a stacked window's slot without changing the group's frame.
        save()
        refresh(g)
    }

    /// Puts both sides of the showing split in their slots. A side that won't get as narrow as its slot
    /// moves the divider (or ends the split if the two can't fit, and the focused side fills the frame).
    func layoutPair(_ g: TabGroup, _ wins: [Tab: AXUIElement]) {
        guard !wins.allSatisfy({ setSlot(g, $0.key, $0.value) }) else { return }
        splitRefused(g)
        if g.isSplitShowing {
            for (t, w) in wins { setSlot(g, t, w) }
        } else {
            switchTo(g, g.activeIndex, activate: false)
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
            var tracked: [TabGroup] = []
            var wanted: [CGWindowID] = []
            if let front {
                for g in groups where !g.dragging && g.shows(front) {
                    if g.resizingSidebar {
                        if let start = g.dragStart?.first { followSidebarEdge(g, from: start) }
                    } else {
                        tracked.append(g)
                        wanted.append(contentsOf: g.shownWIDs)
                    }
                }
            }
            let newProbe = !mouseWasDown || dragProbed != front
            var probe: (window: AXUIElement, wid: CGWindowID)?
            if newProbe {
                dragProbed = front
                draggedWindow = nil
                dropWindow = nil
                movingWindow = false
                dropGroup?.bar.setDropTarget(nil)
                dropGroup = nil
                if front != me, let frontApp, let window = WindowChoice.focused(in: frontApp), let wid = AX.windowID(window) {
                    probe = (window, wid)
                }
            }
            if let wid = probe?.wid ?? (movingWindow ? nil : draggedWindow?.wid), !wanted.contains(wid) {
                wanted.append(wid)
            }
            let frames = Screens.liveBounds(wanted)
            if let probe, let live = frames[probe.wid] {
                draggedWindow = (probe.window, probe.wid, live)
            }
            // 1. A separate window can't stay perfectly glued to another app's window mid-drag,
            //    so a group's bar disappears while its window is moved/resized.
            for g in tracked {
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
            // 2. Offer the exact focused window that moved, once its move has been confirmed.
            if !newProbe, let d = draggedWindow, !movingWindow, let live = frames[d.wid],
               live.origin != d.start.origin, live.size == d.start.size, let frontApp, let bid = front {
                movingWindow = true
                if AX.acceptsTab(d.window, hidden: frontApp.isHidden) {
                    dropWindow = WindowChoice(app: frontApp, bid: bid, window: d.window, wid: d.wid)
                }
            }
            if let dropWindow { updateDropTarget(for: dropWindow) }
        } else if mouseWasDown {
            let target = dropGroup
            let choice = dropWindow
            target?.bar.setDropTarget(nil)
            dropGroup = nil
            dropWindow = nil
            draggedWindow = nil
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
                if let t = g.activeTab { windowChanged(g, t) }   // apply the "stay below the tabs" rule to the final frame
                refreshAll()
                if wasHidden { showAfterDrag(g) }
            }
            after(Timing.resyncHiddenAfterDrag) { self.syncPutAwayFrames() }
            if let target, let choice { add(choice, to: target) }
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
    /// The sidebar snaps to 52 or 160 pt. The window's edge moves to match.
    /// Returns true if it changed the width or frame.
    func sidebarDragEnded(_ g: TabGroup, from s: CGRect) -> Bool {
        guard let tab = g.activeTab, let a = Apps.running(tab.bid), !a.isHidden,
              let w = tab.window, let cur = AX.frame(w),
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

    func updateDropTarget(for choice: WindowChoice) {
        let source = tab(for: choice.wid)?.group
        let mouse = NSEvent.mouseLocation
        var hit: TabGroup?
        for g in groups where g !== source && g.bar.isVisible && g.bar.isOnActiveSpace {
            if g.autoHides { g.revealUntil = Date().addingTimeInterval(Timing.dropTargetReveal) }   // show hidden bars as targets
            if g.bar.dropZone().contains(mouse) { hit = g; break }
        }
        guard hit !== dropGroup else { return }
        dropGroup?.bar.setDropTarget(nil)
        hit?.bar.setDropTarget(choice.title)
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
