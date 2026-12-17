import AppKit
import ApplicationServices

struct NativeTabSet {
    let bar: AXUIElement
    let otherTitles: [String]
    let frame: CGRect?
}

extension AX {
    static func nativeTabSet(_ window: AXUIElement) -> NativeTabSet? {
        for child in elements(window, kAXChildrenAttribute) where string(child, kAXRoleAttribute) == kAXTabGroupRole {
            // AppKit exposes the tabs directly on the title-bar group. A content tab control
            // (such as a preference pane) has no native AXTabButton children.
            let buttons = elements(child, "AXTabs")
            guard buttons.count > 1, string(buttons[0], kAXSubroleAttribute) == "AXTabButton",
                  let selected = element(child, kAXValueAttribute), buttons.contains(selected) else { continue }
            let titles = buttons.filter { $0 != selected }.compactMap { string($0, kAXTitleAttribute) }
            return NativeTabSet(bar: child, otherTitles: titles, frame: frame(window))
        }
        return nil
    }
}

extension Huddle {
    func updateNativeSelection(for tab: Tab) {
        guard let window = tab.window, let watch = appWatches[tab.bid],
              let app = Apps.running(tab.bid), !AX.isSelectedWindow(window, pid: watch.pid) else { return }
        reconcileNativeTabs(watch, app: app)
    }

    /// Only selected native windows appear in AXWindows. AppKit moves the same AXTabGroup to
    /// the new selection, so the cached bar gives us an identity independent of document titles.
    @discardableResult
    func reconcileNativeTabs(_ watch: AppWatch, app: NSRunningApplication,
                             elements: [AXUIElement]? = nil, restoring: Bool = false) -> Set<CGWindowID> {
        guard !screenLocked, !Self.sessionIsLocked else { return [] }
        let grouped = Dictionary(uniqueKeysWithValues: tabs(of: watch.bid).compactMap { entry in
            entry.tab.wid.map { ($0, entry) }
        })
        let released = freed.filter { $0.value.saved.bid == watch.bid }
        let owned = Set(grouped.keys).union(released.keys)
        guard !owned.isEmpty else { return [] }

        let windows: [AXUIElement]
        if let elements {
            windows = elements
        } else {
            let (listed, error) = AX.elementList(watch.application, kAXWindowsAttribute)
            guard error == .success else { return [] }
            windows = listed
        }
        var selected: [CGWindowID: AXUIElement] = [:]
        for window in windows {
            if let id = AX.windowID(window), selected[id] == nil { selected[id] = window }
        }
        guard !selected.isEmpty else { return [] }

        let previous = watch.nativeTabs
        // An ordinary app with every tracked window still independently listed cannot have merged
        // any of those windows. Scan its title bars only when the snapshot shows a missing ID.
        if previous.isEmpty, !restoring, owned.isSubset(of: selected.keys) { return [] }

        let sets = selected.compactMapValues(AX.nativeTabSet)
        let selections = sets.map { WindowTabs.NativeSelection(wid: $0.key, otherTitles: $0.value.otherTitles,
                                                               frame: $0.value.frame) }
        var moved: [CGWindowID: CGWindowID] = [:]
        for wid in owned {
            if let old = previous[wid] {
                if let new = sets.first(where: { $0.value.bar == old.bar })?.key {
                    if new != wid { moved[wid] = new }
                    continue
                }
                // With one tab left AppKit destroys the bar. The remaining document stays in
                // the shared frame. A detached selection becomes a new window at another frame.
                let lastFrame = grouped[wid].flatMap { $0.group.onScreen[$0.tab] } ?? old.frame
                let frame = selected[wid] == nil ? Screens.liveBounds(wid) ?? lastFrame : lastFrame
                if let frame {
                    let siblings = selected.compactMap { (id, window) -> (id: CGWindowID, frame: CGRect)? in
                        guard id != wid, sets[id] == nil, !owned.contains(id),
                              let title = AX.string(window, kAXTitleAttribute), old.otherTitles.contains(title),
                              let bounds = AX.frame(window) else { return nil }
                        return (id, bounds)
                    }
                    let oldStillInFrame = selected[wid].flatMap(AX.frame) == frame
                    if !oldStillInFrame, let id = WindowTabs.remainingNativeWindow(old: frame, candidates: siblings) {
                        moved[wid] = id
                        continue
                    }
                }
            }
            guard selected[wid] == nil else { continue }
            let cachedWindow = grouped[wid]?.tab.window ?? released[wid]?.window
            let title = cachedWindow.flatMap { AX.string($0, kAXTitleAttribute) }
                ?? grouped[wid]?.tab.title ?? released[wid]?.saved.title
            let matches = WindowTabs.nativeSelections(title: title, in: selections)
            let formerFrame = matches.count > 1 ? Screens.liveBounds(wid) : nil
            if let new = WindowTabs.nativeSelection(from: matches, formerFrame: formerFrame) { moved[wid] = new }
        }

        guard !Self.sessionIsLocked else { return [] }
        var rebound = Set<CGWindowID>()
        var removed = Set<Tab>()
        var replacements: [Tab: Tab] = [:]
        var freedChanged = false
        for (wid, aliases) in Dictionary(grouping: moved, by: \.value) {
            guard let window = selected[wid] else { continue }
            let members = aliases.map(\.key)
            // Merge keeps the actual selected window's owner, even across groups. A previous
            // representative which itself detached is no longer the owner of its new window.
            let exactOwner = owned.contains(wid) && moved[wid] == nil ? wid : nil
            let oldOwner = members.first { previous[$0]?.bar == sets[wid]?.bar && previous[$0] != nil }
            let activeOwner = members.filter { id in
                grouped[id].map { $0.tab == $0.group.activeTab } == true
            }.min()
            guard let owner = WindowTabs.nativeOwner(selected: exactOwner, previous: oldOwner,
                                                     active: activeOwner, merged: members) else { continue }
            if owner != wid {
                if let entry = grouped[owner] {
                    let wasParked = parked.remove(owner) != nil
                    if entry.group.presentation?.awaitingRestore == owner {
                        entry.group.presentation?.awaitingRestore = wid
                    }
                    if restoring && entry.tab.window == nil { entry.tab.wid = wid }
                    else {
                        bindWindow(window, wid: wid, to: entry.tab, watch: watch)
                        if wasParked && entry.tab.minimized { parked.insert(wid) }
                    }
                } else if let released = released[owner] {
                    forgetFreedWindow(owner)
                    let saved = released.saved
                    freed[wid] = FreedWindow(saved: SavedFreedWindow(wid: wid, bid: saved.bid, pid: saved.pid,
                                                                     launchDate: saved.launchDate,
                                                                     title: AX.string(window, kAXTitleAttribute)))
                    bindFreedWindow(window, wid: wid, watch: watch)
                    freedChanged = true
                }
                rebound.insert(wid)
            }
            for member in members where member != owner {
                if let entry = grouped[member] {
                    removed.insert(entry.tab)
                    if let survivor = grouped[owner]?.tab { replacements[entry.tab] = survivor }
                } else {
                    forgetFreedWindow(member)
                    freedChanged = true
                }
            }
        }

        watch.nativeTabs = sets.filter { id, _ in
            (owned.contains(id) && moved[id] == nil) || rebound.contains(id)
        }
        if !removed.isEmpty {
            let focused = lastFocused[watch.bid].flatMap { id in removed.first { $0.id == id } }
            detachTabs(removed, activate: false, nativeMerge: true, replacements: replacements)
            if let focused, let survivor = replacements[focused] {
                lastFocused[watch.bid] = survivor.id
            }
            updateHotKeys()
        }
        if freedChanged { saveFreedWindows() }
        if !restoring, !rebound.isEmpty || !removed.isEmpty {
            // Keep the current tab, layout and hover state. Normal refresh will pick up the
            // representative's ID and title; there is no Huddle switch or AX write here.
            for (id, window) in selected where moved[id] != nil { queueNewWindow(window, watch: watch, wid: id) }
            save()
        }
        return rebound
    }
}
