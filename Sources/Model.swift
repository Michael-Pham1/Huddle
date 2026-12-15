import AppKit
import QuartzCore
import ApplicationServices
import Carbon.HIToolbox
import ServiceManagement
import UniformTypeIdentifiers

// MARK: - Group model

final class TabGroup {
    let id: UUID
    var members: [String]          // bundle identifiers, in tab order
    var active: Int
    var frame: CGRect?             // AX coordinates of the shared window frame
    var title: String?             // your name for the group (nil = list the apps)
    var symbol: String?            // its icon in the group switcher: an SF Symbol (nil = its name's first letter)
    var windows: [String: AXUIElement] = [:]
    var windowless: Set<String> = []   // running members with no open window
    var windowlessSince: Date?
    var placingUntil = Date.distantPast   // still waiting for a launching/reopening app's window
    var syncedFrame: CGRect?       // frame the hidden members were last resized to
    var lastFrameFix = Date.distantPast
    var watches: [String: WindowWatch] = [:]   // per on-screen member: its window's move/resize/close notifications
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
    var opening: String?           // app being opened for this group; shown once its window exists
    var split: Split?              // two tabs shown side by side (at most one pair per group)
    var openFocus: String?         // the tab to focus once `opening` has a window (for a split, maybe the other side)
    var placement: TabPlacement = .top
    var sidebarWidth: CGFloat = 200
    /// The window's edge next to the sidebar is being dragged: the sidebar follows it live (see trackDrags).
    var resizingSidebar = false
    /// Single tab → split in a sidebar group: the sidebar stays docked next to the old window until both
    /// sides of the pair are in place (cleared in hideOthers), so its spot never shows the desktop.
    var holdDock = false
    /// Sidebar rows' second line: each tab's window title, cleaned up (see Huddle.cleanTitle).
    var titles: [String: String] = [:]
    let bar = TabBar()

    init(id: UUID = UUID(), members: [String], active: Int = 0, frame: CGRect? = nil) {
        self.id = id
        self.members = members
        self.active = active
        self.frame = frame
    }
    var activeBid: String? { members.indices.contains(active) ? members[active] : nil }
    var name: String { title ?? members.map(Apps.name).joined(separator: " + ") }

    /// A member that can be on screen: open, with a window, and not still opening.
    func available(_ bid: String) -> Bool { opening != bid && !windowless.contains(bid) && Apps.running(bid) != nil }
    /// Both sides of the split can show. While one side's window is closed (or its app quit), the split
    /// waits: the other side shows alone at full size, and reopening the closed side brings the pair back.
    var splitUsable: Bool { split.map { available($0.left) && available($0.right) } ?? false }
    /// The focused tab is a side of the split, and both sides are on screen.
    var isSplitShowing: Bool { split?.contains(activeBid) == true && splitUsable }
    var pairShown = false          // whether the windows were last laid out as a pair (see refresh)
    var onScreen: [String: CGRect] = [:]   // the windows refresh last saw on screen (AX frames), for SplitCurtain
    /// The members on screen: both sides of a showing split, or just the active tab.
    var shownMembers: [String] {
        if isSplitShowing, let s = split { return [s.left, s.right] }
        return activeBid.map { [$0] } ?? []
    }
    func partner(of bid: String) -> String? { split?.partner(of: bid) }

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
    var frameExcludesSidebar: Bool { layout.frameExcludesSidebar }
    var pairArea: CGRect? { frame.map(layout.pairArea) }
    func frame(forPairArea a: CGRect) -> CGRect { layout.frame(forPairArea: a) }
    func footprint(of f: CGRect) -> CGRect { layout.footprint(of: f) }
    func frame(inFootprint o: CGRect) -> CGRect { layout.frame(inFootprint: o) }

    /// Where a member's window goes: the whole group frame, or its half of the pair's area for a side
    /// of the split.
    func slot(_ bid: String) -> CGRect? {
        guard let f = frame else { return nil }
        guard let s = split, s.contains(bid), let slots = layout.splitSlots(in: f) else { return f }
        return bid == s.left ? slots.left : slots.right
    }

    /// Drops the split if a side left the group, and keeps the two tabs next to each other, left first.
    func validateSplit() {
        guard let s = split else { return }
        guard s.left != s.right, members.contains(s.left), let ri = members.firstIndex(of: s.right) else { split = nil; return }
        guard members.firstIndex(of: s.left)! + 1 != ri else { return }
        let focused = activeBid
        members.remove(at: ri)
        members.insert(s.right, at: members.firstIndex(of: s.left)! + 1)
        if let focused, let i = members.firstIndex(of: focused) { active = i }
    }

    func stopObserving() {
        watches.values.forEach { $0.stop() }
        watches = [:]
    }
}

/// Notifications for one on-screen window of a group: the active tab's, or a side of the split. Each
/// side has its own, so a notification always says which app's window it was about.
final class WindowWatch {
    weak var group: TabGroup?
    let bid: String
    let window: AXUIElement
    private(set) var observer: AXObserver?

    init?(_ g: TabGroup, bid: String, window: AXUIElement, pid: pid_t) {
        group = g
        self.bid = bid
        self.window = window
        var obs: AXObserver?
        let created = AXObserverCreate(pid, { _, _, note, refcon in
            guard let refcon else { return }
            let watch = Unmanaged<WindowWatch>.fromOpaque(refcon).takeUnretainedValue()
            guard let g = watch.group, g.watches[watch.bid] === watch else { return }
            switch note as String {
            case kAXUIElementDestroyedNotification: Huddle.shared.windowGone(g, watch, minimized: false)
            case kAXWindowMiniaturizedNotification: Huddle.shared.windowGone(g, watch, minimized: true)
            case kAXTitleChangedNotification: Huddle.shared.updateTitles(g, [watch.bid])
            default: Huddle.shared.windowChanged(g, watch.bid)
            }
        }, &obs)
        guard created == .success, let obs else { return nil }
        observer = obs
        let ref = Unmanaged.passUnretained(self).toOpaque()
        for n in [kAXMovedNotification, kAXResizedNotification, kAXUIElementDestroyedNotification,
                  kAXWindowMiniaturizedNotification, kAXTitleChangedNotification] {
            AXObserverAddNotification(obs, window, n as CFString, ref)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
    }

    func stop() {
        if let o = observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(o), .commonModes) }
        observer = nil
    }
}

/// Two tabs of a group shown side by side. They act as one tab: clicking either shows both.
struct Split: Equatable {
    var left: String
    var right: String
    var ratio: CGFloat             // the left side's share of the group's width
    func contains(_ bid: String?) -> Bool { bid == left || bid == right }
    func partner(of bid: String) -> String? { bid == left ? right : bid == right ? left : nil }
}

struct SavedGroup: Codable {
    var title: String?
    var id: UUID
    var members: [String]
    var active: Int
    var frame: CGRect?
    // Optional, so groups saved before split view still load (and older builds ignore these).
    var split: [String]?           // [left, right]
    var ratio: Double?
    var placement: String?         // nil = top
    var sidebarWidth: Double?
    var symbol: String?            // nil = the name's first letter
}
