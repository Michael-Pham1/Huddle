import AppKit
import QuartzCore
import ApplicationServices
import Carbon.HIToolbox
import ServiceManagement
import UniformTypeIdentifiers

extension Huddle {
    // MARK: Menus

    func addMenu(_ g: TabGroup) -> NSMenu {
        let m = NSMenu()
        let apps = Apps.candidates(excluding: Set(g.members))
        if apps.isEmpty { m.addItem(disabledItem("No other apps are open")) }
        func item(_ a: NSRunningApplication, _ b: String) -> NSMenuItem {
            ActionItem(a.localizedName ?? b, image: a.icon.map(Apps.small)) { [weak g] in
                if let g { Huddle.shared.add(b, to: g) }
            }
        }
        // Apps in no group first, then the ones in other groups, under a heading per group (adding one
        // moves it here).
        for a in apps { if let b = a.bundleIdentifier, group(containing: b) == nil { m.addItem(item(a, b)) } }
        for other in groups where other !== g {
            let inIt = apps.filter { $0.bundleIdentifier.map { other.members.contains($0) } ?? false }
            guard !inIt.isEmpty else { continue }
            if m.items.count > 0 { m.addItem(.separator()) }
            m.addItem(.sectionHeader(title: "Move from \(other.name)"))
            for a in inIt { m.addItem(item(a, a.bundleIdentifier!)) }
        }
        m.addItem(.separator())
        m.addItem(ActionItem("Edit Group…") { [weak g] in if let g { GroupEditor.show(editing: g) } })
        return m
    }

    func tabMenu(_ g: TabGroup, _ i: Int) -> NSMenu {
        let m = NSMenu()
        guard g.members.indices.contains(i) else { return m }
        let bid = g.members[i]
        m.addItem(ActionItem(g.title == nil ? "Name This Group…" : "Rename “\(g.name)”…") { [weak g] in
            if let g { Huddle.shared.rename(g) }
        })
        m.addItem(ActionItem("Edit Group…") { [weak g] in if let g { GroupEditor.show(editing: g) } })
        let icon = submenuItem("Group Icon", groupIconMenu(g))
        icon.image = GroupIcon.image(for: g)
        m.addItem(icon)
        m.addItem(.separator())
        addSplitItems(m, g, for: bid)
        m.addItem(.separator())
        let name = Apps.name(bid), running = Apps.running(bid) != nil
        if running && !g.windowless.contains(bid) {
            m.addItem(ActionItem("Close \(name) Window") { [weak g] in if let g { Huddle.shared.closeWindow(bid, in: g) } })
        }
        if running { m.addItem(ActionItem("Quit \(name)") { [weak g] in if let g { Huddle.shared.quit(bid, in: g) } }) }
        m.addItem(ActionItem("Remove \(name) from Group") { [weak g] in if let g { Huddle.shared.remove(bid, from: g) } })
        m.addItem(ActionItem("Ungroup All") { [weak g] in if let g { Huddle.shared.dissolve(g) } })
        m.addItem(.separator())
        m.addItem(submenuItem("Add App", addMenu(g)))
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

    /// A group in the menu bar menu: go to it (its current tab) or straight to one of its tabs. Nothing else;
    /// editing a group lives on its tabs' right-click menu.
    func groupMenu(_ g: TabGroup) -> NSMenu {
        let m = NSMenu()
        m.addItem(ActionItem("Go to \(g.name)") { [weak g] in
            if let g { Huddle.shared.switchTo(g, g.active, activate: true) }
        })
        m.addItem(.separator())
        for (i, bid) in g.members.enumerated() {
            var title = Apps.name(bid)
            if let badge = DockBadges.current[bid] { title += badge.isEmpty ? "  •" : "  (\(badge))" }
            // ✓ the focused tab, – the other side of a split that's showing.
            let state: NSControl.StateValue = i == g.active ? .on : g.shownMembers.contains(bid) ? .mixed : .off
            m.addItem(ActionItem(title, image: Apps.icon(bid), state: state) { [weak g] in
                if let g { Huddle.shared.switchTo(g, i, activate: true) }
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
        let fb = front?.activationPolicy == .regular ? front?.bundleIdentifier : nil
        let frontBid = fb == me ? nil : fb
        menu.addItem(ActionItem("New Group…") { GroupEditor.show(editing: nil, preselect: frontBid) })
        if let frontBid {
            if group(containing: frontBid) == nil, !groups.isEmpty {
                let sub = NSMenu()
                for g in groups {
                    sub.addItem(ActionItem(g.name, image: Apps.icon(g.activeBid ?? "")) { [weak g] in
                        if let g { Huddle.shared.add(frontBid, to: g) }
                    })
                }
                menu.addItem(submenuItem("Add \(Apps.name(frontBid)) to", sub))
            }
        }

        if !groups.isEmpty {
            menu.addItem(.separator())
            menu.addItem(disabledItem("Groups"))
            for g in groups {
                let item = submenuItem(g.name, groupMenu(g))
                item.image = GroupIcon.image(for: g)
                if g.title != nil { item.toolTip = g.members.map(Apps.name).joined(separator: ", ") }
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())
        // Tab Bar (the owner's order and names): Tab Location, the tab-switch animation toggle, then
        // Vertical Tab Properties (Auto-Hide and how it reveals).
        let barMenu = NSMenu()
        if !groups.isEmpty {
            if let fg = frontBid.flatMap({ group(containing: $0) }) {
                barMenu.addItem(.sectionHeader(title: "Tab Location"))
                for (p, title) in [(TabPlacement.top, "Top"), (.left, "Left"), (.right, "Right")] {
                    barMenu.addItem(ActionItem(title, state: fg.placement == p ? .on : .off) { [weak fg] in
                        if let fg { Huddle.shared.setPlacement(fg, p) }
                    })
                }
            } else {
                barMenu.addItem(.sectionHeader(title: "Tab Location"))
                barMenu.addItem(disabledItem("Click a grouped app first"))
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
        let wantGroups = trusted && groups.count >= 2
        if wantGroups == groupHotKeys.isEmpty {
            if wantGroups {
                for (id, key) in [(UInt32(3), kVK_ANSI_J), (UInt32(4), kVK_ANSI_K)] {
                    var ref: EventHotKeyRef?
                    RegisterEventHotKey(UInt32(key), UInt32(cmdKey | shiftKey), EventHotKeyID(signature: OSType(0x4855444C), id: id),
                                        GetApplicationEventTarget(), 0, &ref)
                    groupHotKeys.append(ref)
                }
            } else {
                groupHotKeys.forEach { if let r = $0 { UnregisterEventHotKey(r) } }
                groupHotKeys.removeAll()
            }
        }
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let want = trusted && front.map { group(containing: $0) != nil } == true
        guard want != !hotKeys.isEmpty else { return }
        if want {
            for (id, key) in [(UInt32(1), kVK_ANSI_J), (UInt32(2), kVK_ANSI_K)] {
                var ref: EventHotKeyRef?
                RegisterEventHotKey(UInt32(key), UInt32(cmdKey), EventHotKeyID(signature: OSType(0x4855444C), id: id),
                                    GetApplicationEventTarget(), 0, &ref)
                hotKeys.append(ref)
            }
        } else {
            hotKeys.forEach { if let r = $0 { UnregisterEventHotKey(r) } }
            hotKeys.removeAll()
        }
    }
}
