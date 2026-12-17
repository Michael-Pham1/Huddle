import AppKit
import ApplicationServices

struct FreedWindow {
    let saved: SavedFreedWindow
    var window: AXUIElement?
    var minimized = false
}

extension Huddle {
    func loadFreedWindows() {
        guard let data = UserDefaults.standard.data(forKey: "freed"),
              let saved = try? JSONDecoder().decode([SavedFreedWindow].self, from: data) else { return }
        for entry in saved {
            guard tab(for: entry.wid) == nil, let app = Apps.running(entry.bid),
                  entry.matches(pid: app.processIdentifier, launchDate: app.launchDate) else { continue }
            freed[entry.wid] = FreedWindow(saved: entry)
        }
    }

    func saveFreedWindows() {
        if freed.isEmpty {
            UserDefaults.standard.removeObject(forKey: "freed")
        } else if let data = try? JSONEncoder().encode(freed.values.map(\.saved).sorted { $0.wid < $1.wid }) {
            UserDefaults.standard.set(data, forKey: "freed")
        }
    }

    func recordRelease(_ tab: Tab) -> Bool {
        guard let wid = tab.wid, let app = Apps.running(tab.bid), let launchDate = app.launchDate else { return false }
        freed[wid] = FreedWindow(saved: SavedFreedWindow(wid: wid, bid: tab.bid, pid: app.processIdentifier,
                                                        launchDate: launchDate, title: tab.title), minimized: tab.minimized)
        return parked.contains(wid)
    }

    func revealReleased(_ tab: Tab, wasParked: Bool) {
        guard let app = Apps.running(tab.bid) else { return }
        if let wid = tab.wid, let w = tab.window, let watch = observeApp(app, bid: tab.bid) {
            bindFreedWindow(w, wid: wid, watch: watch)
        }
        if app.isHidden {
            putAway(tab.bid, app: app, beforeUnhide: true)
            app.unhide()
        }
        if wasParked, let wid = tab.wid, let w = tab.window, AX.setMinimized(w, false) {
            freed[wid]?.minimized = false
        }
        putAway(tab.bid, app: app)
    }

    func bindFreedWindow(_ window: AXUIElement, wid: CGWindowID, watch: AppWatch) {
        guard var entry = freed[wid], entry.saved.pid == watch.pid, entry.saved.bid == watch.bid,
              entry.window.map({ !CFEqual($0, window) }) ?? true else { return }
        if let old = entry.window { watch.forgetFreed(old) }
        entry.window = window
        if let minimized = AX.copy(window, kAXMinimizedAttribute) as? Bool { entry.minimized = minimized }
        freed[wid] = entry
        watch.observeFreed(wid, window: window)
    }

    @discardableResult
    func forgetFreedWindow(_ wid: CGWindowID) -> String? {
        guard let entry = freed.removeValue(forKey: wid) else { return nil }
        if let window = entry.window { appWatches[entry.saved.bid]?.forgetFreed(window) }
        return entry.saved.bid
    }

    func freedWindowChanged(_ wid: CGWindowID, note: String, app: NSRunningApplication, bid: String) {
        switch note {
        case kAXUIElementDestroyedNotification:
            checkClosedWindows([], verifyAX: [], freedIDs: [wid])
        case kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification:
            let minimized = note == kAXWindowMiniaturizedNotification
            guard freed[wid]?.minimized != minimized else { return }
            freed[wid]?.minimized = minimized
            putAway(bid, app: app)
        default: break
        }
    }
}
