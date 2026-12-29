import AppKit
import ApplicationServices

// MARK: - Group model

/// One window of one app, including a native tab set represented by its selection.
/// The Huddle tab's identity survives binding and native selection changes.
final class Tab: Hashable {
    let id: UUID
    let bid: String
    /// The window's number while its app runs (nil once it quits). Saved with the app's pid and launch date.
    var wid: CGWindowID? { didSet { if wid != oldValue { Huddle.shared.tabsChanged() } } }
    var window: AXUIElement?
    var pid: pid_t?
    var launchDate: Date?
    var minimized = false
    var missingFrame = false
    /// Its × was clicked, so it doesn't come back with its app. An app may ask first and stay open: showing the tab
    /// again clears this.
    var closeAsked = false
    /// Added for a window that its app has yet to open (see Huddle.openWindow). Until that window binds, the tab
    /// isn't saved, and it leaves the group if the window never comes.
    var provisional = false
    /// Counts the requests to open this tab, so only the latest one's deadline applies.
    var openAttempt = 0
    /// The window's title as last read (saved, to find the window again), and as a sidebar row shows it.
    var title: String? { didSet { if title != oldValue { shownTitle = Self.shown(title, bid) } } }
    private(set) var shownTitle: String?

    init(id: UUID = UUID(), bid: String, wid: CGWindowID? = nil, title: String? = nil, pid: pid_t? = nil, launchDate: Date? = nil) {
        self.id = id
        self.bid = bid
        self.wid = wid
        self.pid = pid
        self.launchDate = launchDate
        self.title = title
        shownTitle = Self.shown(title, bid)
    }
    private static func shown(_ title: String?, _ bid: String) -> String? {
        title.flatMap { TabRestore.cleanTitle($0, app: Apps.name(bid)) }
    }

    /// As saved: the window number only with the run of the app it belongs to.
    var saved: SavedTab {
        SavedTab(id: id, bid: bid, wid: wid, pid: wid == nil ? nil : pid,
                 launchDate: wid == nil ? nil : launchDate, title: title)
    }

    static func == (a: Tab, b: Tab) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }
}

/// A request to show a specific waiting tab once its window binds.
final class TabOpen {
    let tab: Tab
    let activate: Bool

    init(tab: Tab, activate: Bool) {
        self.tab = tab
        self.activate = activate
    }
}

/// The in-flight handoff. A newer switch replaces it, so late notifications cannot complete an old one.
final class TabPresentation {
    let tab: Tab
    let previous: Tab?
    let focus: Bool
    let activate: Bool
    var awaitingApps = Set<String>()
    /// The selected window is coming back from the Dock. Its app activates once it has landed, or
    /// activation would bring the app's window from another group forward meanwhile.
    var awaitingRestore: CGWindowID?
    var isWaiting: Bool { !awaitingApps.isEmpty || awaitingRestore != nil }

    init(tab: Tab, previous: Tab?, focus: Bool, activate: Bool) {
        self.tab = tab
        self.previous = previous
        self.focus = focus
        self.activate = activate
    }
}

final class TabGroup {
    let id: UUID
    var tabs: [Tab] { didSet {
        cachedBids = nil
        cachedAppPositions = nil
        if activeTab == nil { activeTab = tabs.first }   // an empty group selects its first tab
        Huddle.shared.tabsChanged()
    } }
    private var cachedAppPositions: [WindowTabs.AppPosition]?
    var appPositions: [WindowTabs.AppPosition] {
        if let cachedAppPositions { return cachedAppPositions }
        let positions = WindowTabs.appPositions(in: tabs.map(\.bid))
        cachedAppPositions = positions
        return positions
    }

    func tabLabel(at i: Int, appName: String? = nil) -> String {
        let tab = tabs[i]
        if !placement.isSide, appPositions[i].count > 1, let title = tab.shownTitle { return title }
        return appName ?? Apps.name(tab.bid)
    }
    /// The selected tab, by identity: inserting or reordering tabs can't shift it. Only `detachTabs`
    /// removes tabs, and it picks the next one. Nil only while the group has no tabs.
    var activeTab: Tab?
    /// The selected tab's position (0 while the group has no tabs).
    var activeIndex: Int { activeTab.flatMap { tabs.firstIndex(of: $0) } ?? 0 }
    var frame: CGRect?             // AX coordinates of the shared window frame
    var title: String?             // your name for the group (nil = list the apps)
    var symbol: String?            // its icon in the group switcher: an SF Symbol (nil = its name's first letter)
    var presentation: TabPresentation?
    var syncedFrame: CGRect?       // frame the hidden and stacked windows were last resized to
    var lastFrameFix = Date.distantPast
    var reconcileWork: DispatchWorkItem?       // a pending re-fit of the split's two windows (see Huddle.reconcile)
    var activeWID: CGWindowID?
    var shownWIDs: [CGWindowID] = []   // the windows on screen: the active one, plus the split's other side
    var dragging = false           // bar is hidden while the window is dragged/resized
    var dragStart: [CGRect]?       // the on-screen windows' frames when the mouse went down
    var dragMouseX: CGFloat = 0    // the pointer's x when the mouse went down (screen x is the same in AX and AppKit)
    var revealed = false           // auto-hide: bar currently shown
    var lastHover = Date.distantPast
    var revealUntil = Date.distantPast
    var liveUntil = Date.distantPast   // position the bar from the live (window server) frame until then
    var pendingOpen: TabOpen?
    var opening: Tab? { pendingOpen?.tab }
    var split: Split?              // two tabs shown side by side (at most one pair per group)
    var placement: TabPlacement = .top
    var sidebarWidth: CGFloat = 200
    /// The window's edge next to the sidebar is being dragged: the sidebar follows it live (see trackDrags).
    var resizingSidebar = false
    /// Single tab → split in a sidebar group: the sidebar stays docked next to the old window until both
    /// sides of the pair are in place (cleared in hideOthers), so its spot never shows the desktop.
    var holdDock = false
    let bar = TabBar()

    init(id: UUID = UUID(), tabs: [Tab], active: Int = 0) {
        self.id = id
        self.tabs = tabs
        activeTab = tabs.indices.contains(active) ? tabs[active] : nil
    }
    private var cachedBids: [String]?
    /// The apps with a tab here, each once, in tab order.
    var bids: [String] {
        if let cachedBids { return cachedBids }
        let ordered = Self.bids(of: tabs)
        cachedBids = ordered
        return ordered
    }
    static func bids(of tabs: [Tab]) -> [String] {
        var seen = Set<String>()
        return tabs.compactMap { seen.insert($0.bid).inserted ? $0.bid : nil }
    }
    func tab(_ id: UUID) -> Tab? { tabs.first { $0.id == id } }
    /// The first tab for this app in the group.
    func tab(of bid: String) -> Tab? { tabs.first { $0.bid == bid } }
    var name: String { title ?? bids.map(Apps.name).joined(separator: " + ") }

    /// A tab that can be on screen: its app is open, with a window, and not still opening.
    func available(_ t: Tab) -> Bool { opening != t && t.window != nil && !t.minimized && Apps.running(t.bid) != nil }
    /// Both sides have windows ready to show.
    var splitUsable: Bool { split.map { available($0.left) && available($0.right) } ?? false }
    /// The focused tab is a side of the split, and both sides are on screen.
    var isSplitShowing: Bool { split?.contains(activeTab) == true && splitUsable }
    var onScreen: [Tab: CGRect] = [:]   // the windows refresh last saw on screen (AX frames), for SplitCurtain
    /// The tabs on screen: both sides of a showing split, or just the active tab.
    var shownTabs: [Tab] {
        if isSplitShowing, let s = split { return [s.left, s.right] }
        return activeTab.map { [$0] } ?? []
    }
    /// A saved window ID can be live on another Space before AX lets us bind its element.
    var tabsKeepingAppsVisible: [Tab] {
        if let split, split.contains(activeTab),
           split.left.wid != nil, !split.left.minimized, opening != split.left,
           split.right.wid != nil, !split.right.minimized, opening != split.right {
            return [split.left, split.right]
        }
        guard let tab = activeTab, tab.wid != nil, !tab.minimized, opening != tab else { return [] }
        return [tab]
    }
    /// Whether a tab of `bid`'s is on screen (without building `shownTabs`: trackDrags asks every frame).
    func shows(_ bid: String) -> Bool {
        if isSplitShowing, let s = split { return s.left.bid == bid || s.right.bid == bid }
        return activeTab?.bid == bid
    }
    func partner(of t: Tab) -> Tab? { split?.partner(of: t) }
    /// `bid`'s tab among `candidates`, preferring the active tab.
    func shownTab(of bid: String, among candidates: [Tab]) -> Tab? {
        if let a = activeTab, a.bid == bid, candidates.contains(a) { return a }
        return candidates.first { $0.bid == bid }
    }
    /// Ends the in-flight tab switch.
    func endPresentation() {
        presentation = nil
        holdDock = false
    }
    /// Ends the split; the put-away windows resync to the new slots.
    func endSplit() {
        split = nil
        syncedFrame = nil
    }
    var splitWindows: [Tab: AXUIElement] {
        guard let split, let left = split.left.window, let right = split.right.window else { return [:] }
        return [split.left: left, split.right: right]
    }

    /// The group's geometry (see GroupLayout): everything below forwards to it.
    var layout: GroupLayout {
        GroupLayout(placement: placement, sidebarWidth: sidebarWidth, autoHide: Prefs.autoHide,
                    splitShowing: isSplitShowing, splitRatio: splitUsable ? split?.ratio : nil, holdDock: holdDock)
    }
    var docked: Bool { layout.docked }
    var autoHides: Bool { layout.autoHides }
    var room: Room { layout.room }
    func outer(of f: CGRect) -> CGRect { layout.outer(of: f) }
    func inner(of o: CGRect) -> CGRect { layout.inner(of: o) }
    var pairArea: CGRect? { frame.map(layout.pairArea) }
    func frame(forPairArea a: CGRect) -> CGRect { layout.frame(forPairArea: a) }
    func footprint(of f: CGRect) -> CGRect { layout.footprint(of: f) }
    func frame(inFootprint o: CGRect) -> CGRect { layout.frame(inFootprint: o) }


    /// Where a tab's window goes: the whole group frame, or its half of the pair's area for a side of the split.
    func slot(_ t: Tab) -> CGRect? {
        guard let f = frame else { return nil }
        guard let s = split, s.contains(t), let slots = layout.splitSlots(in: f) else { return f }
        return t == s.left ? slots.left : slots.right
    }

    /// Drops the split if a side left the group, and keeps the two tabs next to each other, left first.
    func validateSplit() {
        guard let s = split else { return }
        guard s.left != s.right, tabs.contains(s.left), let ri = tabs.firstIndex(of: s.right) else { split = nil; return }
        guard tabs.firstIndex(of: s.left)! + 1 != ri else { return }
        tabs.remove(at: ri)
        tabs.insert(s.right, at: tabs.firstIndex(of: s.left)! + 1)
    }

}

/// Two tabs of a group shown side by side. They act as one tab: clicking either shows both.
struct Split: Equatable {
    var left: Tab
    var right: Tab
    var ratio: CGFloat             // the left side's share of the group's width
    func contains(_ t: Tab?) -> Bool { t == left || t == right }
    func partner(of t: Tab) -> Tab? { t == left ? right : t == right ? left : nil }
}
