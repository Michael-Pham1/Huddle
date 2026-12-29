import AppKit

extension Huddle {
    // MARK: Group editing

    /// The group's icon in every bar's switcher (nil = its name's first letter).
    func setSymbol(_ g: TabGroup, _ symbol: String?) {
        g.symbol = symbol
        save()
        for x in groups { x.bar.update(x) }
    }

    /// Applies edits by window number, preserving the order and identity of the tabs that stay.
    func applyEditor(group: TabGroup?, selected: [WindowChoice], listed: Set<CGWindowID>,
                     title: String?, symbol: String?, anchor: CGWindowID?) {
        let selectedIDs = Set(selected.map(\.wid))
        let kept = group?.tabs.filter { tab in
            tab.wid.map { selectedIDs.contains($0) || !listed.contains($0) } ?? true
        } ?? []
        var additions: [(WindowChoice, NSRunningApplication)] = []
        var failures: [String] = []
        for choice in selected where group == nil || tab(for: choice.wid)?.group !== group {
            switch choice.currentApp() {
            case .success(let app): additions.append((choice, app))
            case .failure(let why): failures.append(notAddedReason(choice, why))
            }
        }
        reportNotAdded(failures)
        guard title != nil || !kept.isEmpty || !additions.isEmpty else { return }

        let g = group ?? TabGroup(tabs: [])
        let removed = g.tabs.filter { !kept.contains($0) }
        let released = removed.map { ($0, recordRelease($0)) }
        let transfers = additions.map { choice, app in (choice, app, tab(for: choice.wid)?.tab) }
        detachTabs(Set(removed), activate: false)
        detachTabs(Set(transfers.compactMap { $0.2 }), activate: false, keepsFocus: false)
        if group == nil { groups.append(g) }
        for (choice, app, existing) in transfers { attach(choice, app: app, existing: existing, to: g) }
        g.title = title ?? (g.tabs.isEmpty ? g.title : nil)
        g.symbol = symbol
        g.syncedFrame = nil
        stopWatchingUnusedApps()

        if !g.tabs.isEmpty {
            let preferred = group == nil ? anchor : nil
            let index = preferred.flatMap { wid in g.tabs.firstIndex { $0.wid == wid } } ?? g.activeIndex
            switchTo(g, index, activate: true)
        }
        for (tab, wasParked) in released { revealReleased(tab, wasParked: wasParked) }
        refreshAll()
        saveFreedWindows()
        save()
    }

    func add(_ choice: WindowChoice, to g: TabGroup) {
        guard groups.contains(where: { $0 === g }) else { return }
        let app: NSRunningApplication
        switch choice.currentApp() {
        case .success(let running): app = running
        case .failure(let why): return reportNotAdded([notAddedReason(choice, why)])
        }
        let existing = tab(for: choice.wid)
        guard existing?.group !== g else { return }
        if let existing { detachTabs([existing.tab], activate: false, keepsFocus: false) }
        attach(choice, app: app, existing: existing?.tab, to: g)
        g.syncedFrame = nil
        switchTo(g, g.tabs.count - 1, activate: true)
        saveFreedWindows()
        save()
    }

    private func notAddedReason(_ choice: WindowChoice, _ why: WindowChoice.Unusable) -> String {
        switch why {
        case .notResponding: return notResponding(choice.bid)
        case .gone: return "“\(choice.title)” is no longer available."
        }
    }

    private func notResponding(_ bid: String) -> String { "\(Apps.name(bid)) isn’t responding. Try again in a moment." }

    /// Says why windows you picked weren't added. Shown from the run loop, not the main queue, which would stand
    /// still behind the alert.
    private func reportNotAdded(_ reasons: [String]) {
        guard !reasons.isEmpty else { return }
        var seen = Set<String>()
        let text = reasons.filter { seen.insert($0).inserted }.joined(separator: "\n")
        RunLoop.main.perform(inModes: [.common]) {
            let alert = NSAlert()
            alert.messageText = reasons.count == 1 ? "Couldn’t add the window" : "Couldn’t add \(reasons.count) windows"
            alert.informativeText = text
            NSApp.activate()
            alert.runModal()
        }
    }

    /// Asks a running app with no window for one, and adds it to the group. The tab shows as opening until then,
    /// and goes again if no window comes (see startOpenDeadline).
    func openWindow(of bid: String, in g: TabGroup) {
        guard trusted, !screenLocked, groups.contains(where: { $0 === g }), let app = Apps.running(bid) else { return }
        // Registering with an app that hangs waits out `registrationTimeout` for each notification.
        guard AX.attempt(limit: AX.messagingTimeout, { _ = WindowChoice.focusedWindow(of: app) }) != nil else {
            return reportNotAdded([notResponding(bid)])
        }
        // Watch first, so a window that opens from here on is either found below or reported.
        guard observeApp(app, bid: bid) != nil else { return }
        // It may have opened one since the menu was built.
        let hidden = app.isHidden
        guard let choices = AX.attempt(limit: AX.messagingTimeout, {
            WindowChoice.windowElements(of: app).elements.reversed().compactMap { window -> WindowChoice? in    // the main window first
                guard let wid = AX.windowID(window), AX.acceptsTab(window, hidden: hidden) else { return nil }
                return WindowChoice(app: app, bid: bid, window: window, wid: wid)
            }
        }) else {
            stopWatchingUnusedApps()
            return reportNotAdded([notResponding(bid)])
        }
        for choice in choices {
            if let entry = tab(for: choice.wid), entry.group === g, let i = g.tabs.firstIndex(of: entry.tab) {
                switchTo(g, i, activate: true)
                return
            }
            // `add` says so if it isn't responding. One that can't be used after all doesn't count as its window.
            if case .failure(.gone) = choice.currentApp() { continue }
            add(choice, to: g)
            return
        }
        // The group may already have a tab waiting for this app's window.
        if let i = g.tabs.firstIndex(where: { $0.bid == bid && $0.window == nil }) {
            switchTo(g, i, activate: true)
            return
        }
        let tab = Tab(bid: bid)
        tab.provisional = true
        g.tabs.append(tab)
        switchTo(g, g.tabs.count - 1, activate: true)
    }

    private func attach(_ choice: WindowChoice, app: NSRunningApplication, existing: Tab?, to g: TabGroup) {
        let tab = existing ?? Tab(bid: choice.bid)
        let watch = observeApp(app, bid: choice.bid)
        forgetFreedWindow(choice.wid)
        bindWindow(choice.window, wid: choice.wid, to: tab, watch: watch)
        // A transferred tab may keep its AX element after the source unregisters it.
        watch?.observe(tab, window: choice.window)
        g.tabs.append(tab)
    }

    func remove(_ tab: Tab, from g: TabGroup) {
        updateNativeSelection(for: tab)
        guard g.tabs.contains(tab) else { return }
        whenSwitchedAway(from: tab, in: g) { [weak g] in
            guard let g, g.tabs.contains(tab) else { return }
            let wasParked = self.recordRelease(tab)
            self.detachTabs([tab], activate: false)
            self.revealReleased(tab, wasParked: wasParked)
            self.stopWatchingUnusedApps()
            self.updateHotKeys()
            self.refreshAll()
            self.saveFreedWindows()
            self.save()
        }
    }

    func moveTab(_ g: TabGroup, from: Int, to: Int) {
        guard g.tabs.indices.contains(from), g.tabs.indices.contains(to), from != to else { return }
        let oldSplit = g.split
        let wasShowing = g.isSplitShowing
        let tab = g.tabs.remove(at: from)
        g.tabs.insert(tab, at: to)
        if let s = g.split {
            if let p = s.partner(of: tab), let pi = g.tabs.firstIndex(of: p), let bi = g.tabs.firstIndex(of: tab) {
                // A side dropped on the other side of its partner swaps them; anywhere else ends the split.
                if abs(pi - bi) == 1 {
                    if (bi < pi) != (tab == s.left) { g.split = Split(left: s.right, right: s.left, ratio: 1 - s.ratio) }
                } else {
                    g.split = nil
                }
                g.syncedFrame = nil
            } else {
                g.validateSplit()        // a tab dropped between the two sides goes after the pair
            }
        }
        if g.split != oldSplit {
            splitChanged(g, reshow: wasShowing)
            return
        }
        refreshAll()
        save()
    }

    // MARK: Sidebar

    /// Tabs on top, or a sidebar on the left or right. The group's footprint (window plus tabs) stays
    /// where it is: e.g. a full-width window under a top bar gets narrower by the sidebar's width and
    /// takes back the bar's height.
    func setPlacement(_ g: TabGroup, _ p: TabPlacement) {
        guard p != g.placement else { return }
        keepingFootprint(g) { g.placement = p }
        g.bar.invalidate()
        layoutChanged(g)
    }

    /// The sidebar's width buttons: the sidebar's outer edge stays put and the window gives or takes the
    /// difference (a docked sidebar), like dragging its edge. A floating sidebar just changes width.
    func setSidebarWidth(_ g: TabGroup, _ w: CGFloat) {
        guard g.placement.isSide, w != g.sidebarWidth else { return }
        keepingFootprint(g) { g.sidebarWidth = w }
        layoutChanged(g)
    }

    /// Changes where the tabs go, then refits the shown windows so windows and tabs together stay where they are.
    private func keepingFootprint(_ g: TabGroup, _ change: () -> Void) {
        guard let f = g.frame else { change(); return }
        let o = g.footprint(of: f)
        change()
        let n = Screens.roomForBar(g.frame(inFootprint: o), g.room)
        g.frame = n
        // Move the shown windows now. syncPutAwayFrames moves hidden and stacked windows.
        if g.isSplitShowing { layoutPair(g, g.splitWindows) } else { fitActiveWindow(g, to: n) }
    }

    /// Moves the active tab's window, and takes the frame it ends up with as the group's.
    private func fitActiveWindow(_ g: TabGroup, to f: CGRect) {
        guard let tab = g.activeTab, Apps.running(tab.bid)?.isHidden == false, let w = tab.window else { return }
        AX.setFrame(w, f)
        g.frame = AX.frame(w) ?? f
    }

    private func layoutChanged(_ g: TabGroup) {
        g.syncedFrame = nil
        save()
        refreshAll()
        after(Timing.resyncHidden) { self.syncPutAwayFrames() }
    }

    // MARK: Tab bar settings

    func applyBackground() { for g in groups { g.bar.applyBackground() } }

    /// Tab Background → Color…: switches to the solid color and opens the macOS Colors window (wheel,
    /// palettes, and a hex field under Color Sliders → RGB). The bars follow every change as you pick.
    func pickBackgroundColor() {
        Prefs.background = .color
        applyBackground()
        let p = NSColorPanel.shared
        p.setTarget(nil)
        p.setAction(nil)
        p.showsAlpha = true
        p.mode = .RGB
        p.color = NSColor(hex: Prefs.backgroundHex) ?? .black
        p.isContinuous = true
        p.setTarget(self)
        p.setAction(#selector(backgroundColorPicked(_:)))
        NSApp.activate()
        p.makeKeyAndOrderFront(nil)
    }

    @objc func backgroundColorPicked(_ p: NSColorPanel) {
        Prefs.backgroundHex = p.color.hexString
        Prefs.background = .color
        applyBackground()
    }

    /// `autoHideWas`: Auto-Hide's setting before this change, when it was just toggled.
    func applyBarSettings(autoHideWas: Bool? = nil) {
        for g in groups {
            g.bar.invalidate()
            g.syncedFrame = nil
            g.revealed = false
            g.lastFrameFix = .distantPast
            // A sidebar group: with Auto-Hide on, the window takes the sidebar's space; off, it gives it back.
            // (A split's pair covers that space either way; only how the group frame is counted changes.)
            if let was = autoHideWas, was != Prefs.autoHide, g.placement.isSide, let f = g.frame {
                let n = Prefs.autoHide ? g.outer(of: f) : g.inner(of: f)
                g.frame = n
                if !g.isSplitShowing { fitActiveWindow(g, to: n) }
            }
            if g.isSplitShowing, let f = g.pairArea {
                // The pair moves down (or up) together, keeping the divider.
                let fixed = Screens.clampBelowBar(f, previous: nil, room: g.room)
                if fixed != f {
                    g.frame = g.frame(forPairArea: fixed)
                    layoutPair(g, g.splitWindows)
                }
            } else if let w = g.activeTab?.window, let f = AX.frame(w) {
                let fixed = Screens.clampBelowBar(f, previous: nil, room: g.room)
                if fixed != f { AX.setFrame(w, fixed); g.frame = AX.frame(w) ?? fixed }
            }
            g.bar.setRevealed(!g.autoHides, animated: false)
        }
        updateFastTimer()
        refreshAll()
        after(Timing.resyncHidden) { self.syncPutAwayFrames() }
    }
}
