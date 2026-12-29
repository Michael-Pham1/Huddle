import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ServiceManagement

extension Huddle {
    // MARK: Menus

    func addMenu(_ g: TabGroup) -> NSMenu {
        let menu = NSMenu(title: "Add Window")
        populateAddMenu(menu, for: g)
        return menu
    }

    fileprivate func populateAddMenu(_ menu: NSMenu, for g: TabGroup) {
        menu.removeAllItems()
        var moves: [UUID: [NSMenuItem]] = [:]
        let scan = WindowChoice.scan()
        for section in scan.sections {
            var ungrouped: [NSMenuItem] = []
            for choice in section.windows {
                let owner = tab(for: choice.wid)?.group
                guard owner !== g else { continue }
                let item = ActionItem(choice.title, image: section.icon) { [weak g] in
                    if let g { Huddle.shared.add(choice, to: g) }
                }
                if let owner {
                    moves[owner.id, default: []].append(item)
                } else {
                    ungrouped.append(item)
                }
            }
            if !ungrouped.isEmpty {
                menu.addItem(.sectionHeader(title: section.name))
                ungrouped.forEach(menu.addItem)
            }
        }
        if !scan.unresponsive.isEmpty {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            for app in scan.unresponsive {
                let item = disabledItem("\(app.name) isn’t responding")
                item.image = app.icon
                menu.addItem(item)
            }
        }
        if !scan.windowless.isEmpty {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            menu.addItem(.sectionHeader(title: "Open a New Window"))
            for app in scan.windowless {
                menu.addItem(ActionItem(app.name, image: app.icon) { [weak g] in
                    if let g { Huddle.shared.openWindow(of: app.bid, in: g) }
                })
            }
        }
        // Windows in other groups come last, folded away under a row for each group.
        let movable = groups.compactMap { other in moves[other.id].map { (group: other, items: $0) } }
        if !movable.isEmpty {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            menu.addItem(.sectionHeader(title: "Move from Another Group"))
            for (other, items) in movable {
                menu.addItem(DisclosureItem(other.name, image: GroupIcon.image(for: other), items: items))
                items.forEach(menu.addItem)
            }
        }
        if menu.items.isEmpty { menu.addItem(disabledItem("No other windows are open")) }
        menu.addItem(.separator())
        menu.addItem(editGroupItem(g))
    }

    private func editGroupItem(_ g: TabGroup) -> NSMenuItem {
        ActionItem("Edit Group…") { [weak g] in if let g { GroupEditor.show(editing: g) } }
    }

    func tabMenu(_ g: TabGroup, _ i: Int) -> NSMenu {
        let m = NSMenu()
        guard g.tabs.indices.contains(i) else { return m }
        let tab = g.tabs[i], bid = tab.bid
        m.addItem(ActionItem(g.title == nil ? "Name This Group…" : "Rename “\(g.name)”…") { [weak g] in
            if let g { Huddle.shared.rename(g) }
        })
        m.addItem(editGroupItem(g))
        let icon = submenuItem("Group Icon", groupIconMenu(g))
        icon.image = GroupIcon.image(for: g)
        m.addItem(icon)
        m.addItem(.separator())
        addSplitItems(m, g, for: tab)
        m.addItem(.separator())
        let name = Apps.name(bid), running = Apps.running(bid) != nil
        if running && tab.wid != nil {
            m.addItem(ActionItem("Close Window") { [weak g] in if let g { Huddle.shared.closeWindow(tab, in: g) } })
        }
        m.addItem(ActionItem("Remove Window from Group") { [weak g] in if let g { Huddle.shared.remove(tab, from: g) } })
        if running { m.addItem(ActionItem("Quit \(name)") { [weak g] in if let g { Huddle.shared.quit(tab, in: g) } }) }
        m.addItem(ActionItem("Ungroup All") { [weak g] in if let g { Huddle.shared.dissolve(g) } })
        m.addItem(.separator())
        m.addItem(submenuItem("Add Window", AddWindowSubmenu(group: g)))
        return m
    }

    /// Picks the group's icon in the switcher: its name's first letter, or a symbol.
    func groupIconMenu(_ g: TabGroup) -> NSMenu {
        let m = NSMenu()
        m.addItem(ActionItem("Letter “\(GroupIcon.letter(g))”", image: GroupIcon.image(symbol: nil, letter: GroupIcon.letter(g)),
                             state: g.symbol == nil ? .on : .off) { [weak g] in
            if let g { Huddle.shared.setSymbol(g, nil) }
        })
        m.addItem(.separator())
        for c in GroupIcon.choices {
            m.addItem(ActionItem(c.label, image: GroupIcon.image(symbol: c.symbol, letter: ""),
                                 state: g.symbol == c.symbol ? .on : .off) { [weak g] in
                if let g { Huddle.shared.setSymbol(g, c.symbol) }
            })
        }
        return m
    }

    /// A group in the menu bar menu can jump to a tab or accept windows if it is empty.
    func groupMenu(_ g: TabGroup) -> NSMenu {
        let m = NSMenu()
        if g.tabs.isEmpty {
            m.addItem(submenuItem("Add Window", AddWindowSubmenu(group: g)))
            m.addItem(editGroupItem(g))
            return m
        }
        m.addItem(ActionItem("Go to \(g.name)") { [weak g] in
            if let g { Huddle.shared.switchTo(g, g.activeIndex, activate: true) }
        })
        m.addItem(.separator())
        for (i, t) in g.tabs.enumerated() {
            var title = g.tabLabel(at: i)
            let position = g.appPositions[i]
            if g.placement.isSide, let windowTitle = t.shownTitle,
               g.sidebarWidth >= sidebarMinTitles || position.count > 1 {
                title += " — \(windowTitle)"
            }
            if position.showsUnreadBadge, let badge = DockBadges.current[t.bid] {
                title += badge.isEmpty ? "  •" : "  (\(badge))"
            }
            // ✓ the focused tab, – the other side of a split that's showing.
            let state: NSControl.StateValue = t == g.activeTab ? .on : g.shownTabs.contains(t) ? .mixed : .off
            m.addItem(ActionItem(title, image: Apps.icon(t.bid), state: state) { [weak g] in
                if let g, let index = g.tabs.firstIndex(of: t) { Huddle.shared.switchTo(g, index, activate: true) }
            })
        }
        return m
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        trusted = AXIsProcessTrusted()
        if !trusted {
            menu.addItem(ActionItem("⚠︎ Grant Accessibility Access…") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
            })
            menu.addItem(.separator())
        }

        // The app you were using before clicking the menu bar icon.
        let front = NSWorkspace.shared.frontmostApplication
        let frontBid = front?.activationPolicy == .regular ? front?.bundleIdentifier : nil
        var wid: CGWindowID?, addable: WindowChoice?, unresponsive: NSMenuItem?
        if trusted, let front, let bid = frontBid, bid != me {
            let answer = AX.ask { () -> (CGWindowID, WindowChoice?)? in
                guard let window = WindowChoice.focusedWindow(of: front), let id = AX.windowID(window) else { return nil }
                guard !groups.isEmpty, tab(for: id) == nil, AX.acceptsTab(window, hidden: front.isHidden) else { return (id, nil) }
                return (id, WindowChoice(app: front, bid: bid, window: window, wid: id))
            }
            if let answer { (wid, addable) = (answer?.0, answer?.1) } else {
                unresponsive = disabledItem("\(Apps.name(bid)) isn’t responding")
            }
        }
        let frontGroup = wid.flatMap { tab(for: $0)?.group }
        menu.addItem(ActionItem("New Group…") { GroupEditor.show(editing: nil, preselect: wid) })
        if let choice = addable {
            let sub = NSMenu()
            for g in groups {
                sub.addItem(ActionItem(g.name, image: GroupIcon.image(for: g)) { [weak g] in
                    if let g { Huddle.shared.add(choice, to: g) }
                })
            }
            menu.addItem(submenuItem("Add “\(choice.title)” to", sub))
        } else if let unresponsive, !groups.isEmpty {
            menu.addItem(unresponsive)
        }

        if !groups.isEmpty {
            menu.addItem(.separator())
            menu.addItem(disabledItem("Groups"))
            for g in groups {
                let item = submenuItem(g.name, groupMenu(g))
                item.image = GroupIcon.image(for: g)
                if g.title != nil { item.toolTip = g.bids.map(Apps.name).joined(separator: ", ") }
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())
        // Tab Bar (the owner's order and names): Tab Location, the tab-switch animation toggle, then
        // Vertical Tab Properties (Auto-Hide and how it reveals).
        let barMenu = NSMenu()
        if !groups.isEmpty {
            if let fg = frontGroup {
                barMenu.addItem(.sectionHeader(title: "Tab Location"))
                for (p, title) in [(TabPlacement.top, "Top"), (.left, "Left"), (.right, "Right")] {
                    barMenu.addItem(ActionItem(title, state: fg.placement == p ? .on : .off) { [weak fg] in
                        if let fg { Huddle.shared.setPlacement(fg, p) }
                    })
                }
            } else {
                barMenu.addItem(.sectionHeader(title: "Tab Location"))
                barMenu.addItem(disabledItem(unresponsive?.title ?? "Click a grouped app first"))
            }
            barMenu.addItem(.separator())
        }
        // The tab-switch animation: one toggle, no heading needed.
        barMenu.addItem(ActionItem("Animate Tab Switching", state: Prefs.animateTabs ? .on : .off) {
            Prefs.animateTabs.toggle()
        })
        barMenu.addItem(.separator())
        barMenu.addItem(.sectionHeader(title: "Vertical Tab Properties"))
        barMenu.addItem(ActionItem("Auto-Hide", state: Prefs.autoHide ? .on : .off) {
            let was = Prefs.autoHide
            Prefs.autoHide.toggle()
            Huddle.shared.applyBarSettings(autoHideWas: was)
        })
        barMenu.addItem(ActionItem("Fade In", state: Prefs.revealStyle == .fade ? .on : .off) {
            Prefs.revealStyle = .fade; Huddle.shared.applyBarSettings()
        })
        barMenu.addItem(ActionItem("Slide In", state: Prefs.revealStyle == .slide ? .on : .off) {
            Prefs.revealStyle = .slide; Huddle.shared.applyBarSettings()
        })
        barMenu.addItem(.separator())
        barMenu.addItem(.sectionHeader(title: "Tab Background"))
        barMenu.addItem(ActionItem("Liquid Glass", state: Prefs.background == .glass ? .on : .off) {
            Prefs.background = .glass; Huddle.shared.applyBackground()
        })
        barMenu.addItem(ActionItem("Color (\(Prefs.backgroundHex))…", state: Prefs.background == .color ? .on : .off) {
            Huddle.shared.pickBackgroundColor()
        })
        menu.addItem(submenuItem("Tab Bar", barMenu))
        let enabled = SMAppService.mainApp.status == .enabled
        menu.addItem(ActionItem("Open at Login", state: enabled ? .on : .off) {
            do {
                if enabled { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() }
            } catch { NSLog("Huddle: login item change failed: \(error)") }
        })
        menu.addItem(ActionItem("Quit Huddle") { NSApp.terminate(nil) })
    }

    // MARK: Hotkeys (⌘J previous tab, ⌘K next tab; ⌘⇧J previous group, ⌘⇧K next group)
    // The tab keys are only registered while a grouped app is frontmost, so ⌘J/⌘K keep working normally
    // everywhere else. The group keys work from any app (the owner's choice), while there are two groups.

    func registerHotKeys() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            let id = hk.id
            DispatchQueue.main.async {
                switch id {
                case 1: Huddle.shared.cycle(-1)          // ⌘J = previous tab (left)
                case 2: Huddle.shared.cycle(1)           // ⌘K = next tab (right)
                case 3: Huddle.shared.cycleGroup(-1)     // ⌘⇧J = previous group
                case 4: Huddle.shared.cycleGroup(1)      // ⌘⇧K = next group
                default: break
                }
            }
            return noErr
        }, 1, &spec, nil, nil)
    }

    func updateHotKeys() {
        guard trusted else { setHotKeys(&groupHotKeys, on: false); setHotKeys(&hotKeys, on: false); return }
        setHotKeys(&groupHotKeys, on: nonemptyGroups.count >= 2, modifiers: cmdKey | shiftKey, firstID: 3)
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        setHotKeys(&hotKeys, on: front.map(groupedBids.contains) == true, modifiers: cmdKey, firstID: 1)
    }

    /// Registers or drops a previous (J) and next (K) pair, if that isn't how it is already. The IDs are the ones
    /// `registerHotKeys` handles.
    private func setHotKeys(_ keys: inout [EventHotKeyRef?], on: Bool, modifiers: Int = 0, firstID: UInt32 = 0) {
        guard on == keys.isEmpty else { return }
        guard on else {
            keys.forEach { if let k = $0 { UnregisterEventHotKey(k) } }
            keys.removeAll()
            return
        }
        for (i, key) in [kVK_ANSI_J, kVK_ANSI_K].enumerated() {
            var ref: EventHotKeyRef?
            RegisterEventHotKey(UInt32(key), UInt32(modifiers), EventHotKeyID(signature: OSType(0x4855444C), id: firstID + UInt32(i)),
                                GetApplicationEventTarget(), 0, &ref)
            keys.append(ref)
        }
    }
}


/// Defers AX enumeration until the user opens this submenu.
private final class AddWindowSubmenu: NSMenu, NSMenuDelegate {
    private weak var group: TabGroup?

    init(group: TabGroup) {
        self.group = group
        super.init(title: "Add Window")
        addItem(disabledItem("No other windows are open"))
        delegate = self
    }

    required init(coder: NSCoder) { fatalError() }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if let group { Huddle.shared.populateAddMenu(menu, for: group) }
    }
}
