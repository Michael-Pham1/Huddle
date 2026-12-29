import Foundation
import CoreGraphics

// MARK: - Saved groups (UserDefaults `groups`, as JSON)
//
// `main`'s build reads the same key, so the old fields keep their meaning: `members` is each app with a tab,
// once, in tab order, and `active` and `split` name apps. Window tabs only add new keys. Pure (no apps,
// windows or settings), so it's tested (Tests/main.swift).

struct SavedGroup: Codable, Equatable {
    var title: String?
    var id: UUID
    var members: [String]          // bundle IDs, each once, in tab order
    var active: Int                // the active tab's app, as an index into `members`
    var frame: CGRect?
    // Optional, so groups saved before split view still load (and older builds ignore these).
    var split: [String]?           // [left, right] apps
    var ratio: Double?
    var placement: String?         // nil = top
    var sidebarWidth: Double?
    var symbol: String?            // nil = the name's first letter
    // Window tabs. Missing in saves from before them, and after `main`'s build saved (it drops keys it doesn't know).
    var tabs: [SavedTab]?
    var activeTab: UUID?
    var splitTabs: [UUID]?         // [left, right]
}

/// A tab and what finds its window again. A window number only means something for the run of the app that
/// had it, so the app's pid and launch date go with it.
struct SavedTab: Codable, Equatable {
    var id: UUID
    var bid: String
    var wid: CGWindowID?
    var pid: pid_t?
    var launchDate: Date?
    var title: String?             // the window's title as last read

    func matches(pid: pid_t, launchDate: Date?) -> Bool {
        sameAppRun(savedPID: self.pid, savedDate: self.launchDate, pid: pid, launchDate: launchDate)
    }
}

/// A released window is identified only within the app run that owned its window number.
struct SavedFreedWindow: Codable, Equatable {
    let wid: CGWindowID
    let bid: String
    let pid: pid_t
    let launchDate: Date
    var title: String? = nil

    func matches(pid: pid_t, launchDate: Date?) -> Bool {
        sameAppRun(savedPID: self.pid, savedDate: self.launchDate, pid: pid, launchDate: launchDate)
    }
}

extension SavedGroup {
    /// What the group comes back as: its tabs, the active tab's index, and the split's two tab ids. A save
    /// without tabs gets one tab per member app, with no window yet. A saved window number is kept only while
    /// `sameRun` says its app is still the run that saved it (same pid and launch date): after a relaunch or a
    /// reboot the number could name another window.
    func restore(sameRun: (SavedTab) -> Bool) -> (tabs: [SavedTab], active: Int, split: [UUID]?) {
        var tabs = self.tabs ?? []
        if tabs.isEmpty { tabs = members.map { SavedTab(id: UUID(), bid: $0) } }
        for i in tabs.indices where tabs[i].wid != nil && !sameRun(tabs[i]) { tabs[i].wid = nil }
        func first(_ bid: String) -> Int? { tabs.firstIndex { $0.bid == bid } }
        let byApp = members.isEmpty ? nil : first(members[min(max(0, active), members.count - 1)])
        let active = activeTab.flatMap { id in tabs.firstIndex { $0.id == id } } ?? byApp ?? 0
        let split = splitTabs ?? self.split?.compactMap { b in first(b).map { tabs[$0].id } }
        return (tabs, active, split?.count == 2 ? split : nil)
    }
}

private func sameAppRun(savedPID: pid_t?, savedDate: Date?, pid: pid_t, launchDate: Date?) -> Bool {
    savedPID == pid && savedDate != nil && savedDate == launchDate
}

/// The grace uses monotonic time and accrues only while Huddle can inspect the session.
struct RestoreGrace {
    private var remaining: TimeInterval
    private var started: TimeInterval?
    init(duration: TimeInterval) { remaining = duration }

    mutating func resume(at now: TimeInterval) {
        if started == nil { started = now }
    }

    mutating func pause(at now: TimeInterval) {
        remaining = timeLeft(at: now)
        started = nil
    }

    func timeLeft(at now: TimeInterval) -> TimeInterval {
        max(0, remaining - (started.map { now - $0 } ?? 0))
    }

    func expired(at now: TimeInterval, locked: Bool) -> Bool {
        !locked && started != nil && timeLeft(at: now) == 0
    }
}

/// What a tab leaving its group means. Also pure.
enum Departure {
    /// Whether an app lost the front because its shown window closed (or it quit), rather than you switching away.
    /// Then the window is still open, if perhaps on another Space, or it was hidden or minimized. If the window
    /// server can't say, you stay where you are.
    static func lostFrontByClosing(windowOpen: Bool?, appHidden: Bool, minimized: Bool) -> Bool {
        windowOpen == false && !appHidden && !minimized
    }

    /// Whether an app that quit at `left` and was launched again at `launched` gets its tabs back: it was only gone
    /// for `window`, or it was updated. The new process can launch shortly before the old one is gone. One that was
    /// already running well before isn't the app coming back.
    static func returns(left: Date, launched: Date, within window: TimeInterval, oldVersion: String?, newVersion: String?) -> Bool {
        let gone = launched.timeIntervalSince(left)
        guard gone >= -window else { return false }
        if gone <= window { return true }
        guard let oldVersion, let newVersion else { return false }
        return oldVersion != newVersion
    }

    /// The tab order once `returning` are back among `now`. Each goes after the nearest tab that was before it in
    /// `old` and is still there, else before the nearest one after it, else last.
    static func order(_ now: [UUID], returning: Set<UUID>, as old: [UUID]) -> [UUID] {
        var result = now
        for (i, id) in old.enumerated() where returning.contains(id) && !result.contains(id) {
            if let before = old[..<i].last(where: result.contains) {
                result.insert(id, at: result.firstIndex(of: before)! + 1)
            } else if let after = old[(i + 1)...].first(where: result.contains) {
                result.insert(id, at: result.firstIndex(of: after)!)
            } else {
                result.append(id)
            }
        }
        return result
    }
}

/// An app's tabs from when it quit (UserDefaults `departures`), to put them back if it returns (see Departure.returns).
struct SavedDeparture: Codable, Equatable {
    var bid: String
    var left: Date
    var version: String?
    var places: [SavedPlace]

    /// Missing or unreadable data loads as empty.
    static func load(_ data: Data?) -> [SavedDeparture] {
        data.flatMap { try? JSONDecoder().decode([SavedDeparture].self, from: $0) } ?? []
    }
}

/// Where some tabs were in one group.
struct SavedPlace: Codable, Equatable {
    var group: UUID
    var order: [UUID]              // all of the group's tabs then
    var tabs: [SavedTab]           // the ones that left, without the window numbers of the run that ended
    var active: UUID?              // the group's active tab, if it left
    var split: [UUID]?             // [left, right], if a side left
    var ratio: Double?

    /// Nil if none of `leaving` is in the group.
    init?(_ g: SavedGroup, leaving: Set<UUID>) {
        let all = g.tabs ?? []
        tabs = all.filter { leaving.contains($0.id) }.map { SavedTab(id: $0.id, bid: $0.bid, title: $0.title) }
        guard !tabs.isEmpty else { return nil }
        group = g.id
        order = all.map(\.id)
        active = g.activeTab.flatMap { leaving.contains($0) ? $0 : nil }
        if let sides = g.splitTabs, sides.count == 2, sides.contains(where: leaving.contains) {
            split = sides
            ratio = g.ratio
        }
    }

    /// One place per group, from what left over a short time, oldest first. An app's windows can close one by one
    /// before it quits, so how the group was before the first one went counts.
    static func merged(_ places: [SavedPlace]) -> [SavedPlace] {
        var result: [SavedPlace] = []
        for p in places {
            guard let i = result.firstIndex(where: { $0.group == p.group }) else { result.append(p); continue }
            result[i].order = Departure.order(result[i].order, returning: Set(p.order), as: p.order)
            result[i].tabs += p.tabs.filter { t in !result[i].tabs.contains { $0.id == t.id } }
            result[i].active = result[i].active ?? p.active
            if result[i].split == nil { (result[i].split, result[i].ratio) = (p.split, p.ratio) }
        }
        return result
    }
}

enum TabRestore {
    struct Window {
        let wid: CGWindowID
        let title: String?
    }

    struct Result {
        var matches: [UUID: CGWindowID] = [:]
        var extras: [CGWindowID] = []
        var drops: [UUID] = []
    }

    /// The input is one app's waiting tabs in saved order. Live reservations cover windows AX
    /// can't see on another Space. The caller excludes windows that are freed or already bound.
    static func match(_ tabs: [SavedTab], windows: [Window], pid: pid_t, launchDate: Date?,
                      appName: String, reserved: Set<CGWindowID> = [], finalize: Bool,
                      hasBoundTab: Bool = false, preferred: UUID? = nil) -> Result {
        var result = Result()
        var available = windows.map(Optional.some)
        func claim(_ tab: SavedTab, where matches: (Window) -> Bool) {
            guard let i = available.firstIndex(where: { $0.map(matches) == true }) else { return }
            result.matches[tab.id] = available[i]?.wid
            available[i] = nil
        }

        for tab in tabs where tab.matches(pid: pid, launchDate: launchDate) {
            claim(tab) { $0.wid == tab.wid }
        }
        let unresolved = tabs.filter { result.matches[$0.id] == nil }
        let waiting = unresolved.filter { tab in
            !tab.matches(pid: pid, launchDate: launchDate) || tab.wid.map(reserved.contains) != true
        }

        // Discord's initial pop-out title is replaced with the stream name by an AX title event.
        func title(_ raw: String?) -> String? {
            guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  finalize || appName != "Discord" || raw != "Discord Popout" else { return nil }
            return raw
        }
        for tab in waiting {
            if let exact = title(tab.title) { claim(tab) { title($0.title) == exact } }
        }
        for tab in waiting where result.matches[tab.id] == nil {
            if let cleaned = cleanTitle(title(tab.title), app: appName) {
                claim(tab) { cleanTitle(title($0.title), app: appName) == cleaned }
            }
        }
        let unmatched = waiting.filter { result.matches[$0.id] == nil }
        // Give named tabs the full grace for a title event. Legacy and untitled tabs can bind in order.
        if finalize || unmatched.allSatisfy({ $0.title == nil }) {
            let leftovers = available.compactMap { $0 }
            for (tab, window) in zip(unmatched, leftovers) {
                result.matches[tab.id] = window.wid
            }
            result.extras = leftovers.dropFirst(unmatched.count).map(\.wid)
        }
        if finalize {
            var drops = unmatched.filter { result.matches[$0.id] == nil }
            if !hasBoundTab && result.matches.isEmpty && unresolved.count == waiting.count,
               let keep = drops.first(where: { $0.id == preferred }) ?? drops.first {
                drops.removeAll { $0.id == keep.id }
            }
            result.drops = drops.map(\.id)
        }
        return result
    }

    /// A window title as a sidebar row shows it: without the app's own name when that's tacked on with a
    /// separator ("general - CMUSV - Slack" → "general - CMUSV"), and nil when nothing else is left.
    static func cleanTitle(_ raw: String?, app: String) -> String? {
        func tidy(_ s: String) -> String {
            s.replacingOccurrences(of: "\u{200E}", with: "").replacingOccurrences(of: "\u{200F}", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard var t = raw.map(tidy), !t.isEmpty else { return nil }
        let name = tidy(app)
        for sep in [" - ", " — ", " – ", " | ", " · "] {
            if t.hasSuffix(sep + name) { t = String(t.dropLast(sep.count + name.count)) }
            if t.hasPrefix(name + sep) { t = String(t.dropFirst(sep.count + name.count)) }
        }
        t = tidy(t)
        return t.isEmpty || t.caseInsensitiveCompare(name) == .orderedSame ? nil : t
    }

}
