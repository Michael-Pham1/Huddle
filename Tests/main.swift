// Tests for the pure code (Sources/Layout.swift, Sources/Saved.swift). Run with ./test.sh.
// A tiny harness: XCTest needs Xcode, which isn't usable on this machine (see build.sh).

import AppKit

var failures = 0
var checks = 0

func check(_ ok: Bool, _ what: @autoclosure () -> String, line: Int = #line) {
    checks += 1
    if !ok { failures += 1; print("FAIL (line \(line)): \(what())") }
}
func same(_ a: CGRect, _ b: CGRect, _ what: String, line: Int = #line) {
    check(abs(a.minX - b.minX) < 0.01 && abs(a.minY - b.minY) < 0.01 && abs(a.width - b.width) < 0.01
          && abs(a.height - b.height) < 0.01, "\(what): \(a) ≠ \(b)", line: line)
}
func same(_ a: CGFloat, _ b: CGFloat, _ what: String, line: Int = #line) {
    check(abs(a - b) < 0.0001, "\(what): \(a) ≠ \(b)", line: line)
}

let screen = CGRect(x: 0, y: 33, width: 1470, height: 923)      // a laptop's usable area, AX coordinates
let win = CGRect(x: 200, y: 100, width: 900, height: 700)
let placements: [TabPlacement] = [.top, .left, .right]

func layout(_ p: TabPlacement, width: CGFloat = 160, autoHide: Bool = false, split: Bool = false,
            ratio: CGFloat? = nil, holdDock: Bool = false) -> GroupLayout {
    GroupLayout(placement: p, sidebarWidth: width, autoHide: autoHide, splitShowing: split, splitRatio: ratio, holdDock: holdDock)
}

// MARK: GroupLayout: inverses

for p in placements {
    for autoHide in [false, true] {
        let l = layout(p, autoHide: autoHide)
        same(l.inner(of: l.outer(of: win)), win, "inner(outer) \(p) autoHide=\(autoHide)")
        same(l.frame(inFootprint: l.footprint(of: win)), win, "frame(inFootprint: footprint) \(p) autoHide=\(autoHide)")
        same(l.frame(forPairArea: l.pairArea(of: win)), win, "frame(forPairArea: pairArea) \(p) autoHide=\(autoHide)")
    }
}

// MARK: GroupLayout: docking and the space kept clear

check(layout(.left).docked, "a left sidebar docks")
check(!layout(.top).docked, "a top bar doesn't dock")
check(!layout(.left, autoHide: true).docked, "Auto-Hide floats a sidebar")
check(!layout(.left, split: true).docked, "a showing split floats a sidebar")
check(layout(.left, split: true).autoHides, "a sidebar over a split auto-hides")
check(!layout(.left, split: true, holdDock: true).autoHides, "holdDock keeps it docked until the pair is in place")
check(!layout(.top, split: true).autoHides, "a top bar over a split doesn't auto-hide")
check(layout(.top).room == Room(top: barHeight), "top bar keeps its height clear")
check(layout(.top, autoHide: true).room == Room(), "Auto-Hide keeps nothing clear")
check(layout(.left, width: 52).room == Room(left: 52), "docked left sidebar keeps its width clear")
check(layout(.right, split: true).room == Room(), "a floating sidebar keeps nothing clear")
same(layout(.left).footprint(of: win), CGRect(x: 40, y: 100, width: 1060, height: 700), "left footprint")
same(layout(.top).footprint(of: win), CGRect(x: 200, y: 100 - barHeight, width: 900, height: 700 + barHeight), "top footprint")

// MARK: GroupLayout: split slots

do {
    check(layout(.top).splitSlots(in: win) == nil, "no slots without a usable split")
    let l = layout(.left, split: true, ratio: 0.4)
    let area = l.pairArea(of: win)
    same(area, CGRect(x: 40, y: 100, width: 1060, height: 700), "a sidebar group's pair also covers the sidebar's space")
    if let s = l.splitSlots(in: win) {
        same(s.left.width + s.right.width, area.width, "the halves fill the area")
        same(s.left.maxX, s.right.minX, "the halves meet")
        same(s.left.width, (area.width * 0.4).rounded(), "the divider follows the ratio, whole points")
    } else {
        check(false, "split slots exist")
    }
}

// MARK: Geometry.fit / clear

do {
    let room = Room(left: 52)
    let off = CGRect(x: -100, y: 0, width: 2000, height: 1200)
    let f = Geometry.fit(off, room: room, in: screen)
    check(screen.contains(f), "fit stays on screen: \(f)")
    same(f.minX, 52, "fit leaves the sidebar's room")
    same(f.width, 1470 - 52, "fit shrinks to the room left")

    // The window's top edge dragged up under the top bar: the bottom edge stays put.
    let prev = CGRect(x: 200, y: 200, width: 900, height: 600)
    let dragged = CGRect(x: 200, y: 40, width: 900, height: 760)
    let c = Geometry.clear(dragged, previous: prev, room: Room(top: barHeight), in: screen)
    same(c.minY, screen.minY + barHeight, "clear: top edge below the bar")
    same(c.maxY, dragged.maxY, "clear: a dragged top edge keeps the bottom edge")

    // The whole window moved up: it shifts down instead (same size).
    let moved = CGRect(x: 200, y: 40, width: 900, height: 600)
    let m = Geometry.clear(moved, previous: prev, room: Room(top: barHeight), in: screen)
    same(m.height, 600, "clear: a moved window keeps its size")
    same(m.minY, screen.minY + barHeight, "clear: a moved window shifts below the bar")

    // Into a right sidebar's space.
    let r = Geometry.clear(CGRect(x: 700, y: 100, width: 760, height: 600), previous: nil, room: Room(right: 160), in: screen)
    same(r.maxX, screen.maxX - 160, "clear: out of the right sidebar's space")
    let ok = CGRect(x: 300, y: 200, width: 600, height: 500)
    same(Geometry.clear(ok, previous: nil, room: Room(top: barHeight), in: screen), ok, "clear leaves a window that's clear alone")
}

// MARK: Geometry.restored

do {
    let room = Room(left: 52), size = CGSize(width: 800, height: 600)
    for (x, y, side) in [(1700, 100, "right"), (-1500, 100, "left"), (200, 1200, "below"), (200, -1100, "above"), (200, 900, "nearly below")] {
        let f = Geometry.restored(CGRect(origin: CGPoint(x: x, y: y), size: size), room: room, in: screen)
        check(screen.contains(f) && f.minX >= 52, "a frame from a display that's gone (\(side)) comes back on screen: \(f)")
        check(f.size == size, "and keeps its size (\(side))")
    }
    let partly = CGRect(x: 900, y: 200, width: 800, height: 600)
    same(Geometry.restored(partly, room: room, in: screen), partly, "a frame partly off the screen stays where it was")
}

// MARK: Geometry: sidebar width, split ratio, edge drags

same(Geometry.snapWidth(20), sidebarIconsOnly, "snap: narrow → icons")
same(Geometry.snapWidth(100), sidebarIconsOnly, "snap: below halfway → icons")
same(Geometry.snapWidth(110), sidebarMinTitles, "snap: past halfway → titles")
same(Geometry.snapWidth(500), sidebarMinTitles, "snap: wide → titles")

same(Geometry.clampedRatio(0.5, width: 1000, minLeft: 0, minRight: 0), 0.5, "ratio: room for both")
same(Geometry.clampedRatio(0.1, width: 1000, minLeft: 0, minRight: 0), 0.2, "ratio: a side keeps 200 pt")
same(Geometry.clampedRatio(0.5, width: 1000, minLeft: 680, minRight: 0), 0.68, "ratio: the left app's minimum")
same(Geometry.clampedRatio(0.5, width: 1000, minLeft: 0, minRight: 788), 0.212, "ratio: the right app's minimum")
same(Geometry.clampedRatio(0.5, width: 1000, minLeft: 680, minRight: 788), 0.5, "ratio: can't fit both → 0.5")
same(Geometry.clampedRatio(0.3, width: 0, minLeft: 0, minRight: 0), 0.3, "ratio: no width → unchanged")

do {
    let s = CGRect(x: 200, y: 100, width: 900, height: 700)
    check(Geometry.isSidebarEdgeDrag(.left, from: s, to: CGRect(x: 250, y: 100, width: 850, height: 700)), "left edge dragged")
    check(!Geometry.isSidebarEdgeDrag(.left, from: s, to: CGRect(x: 250, y: 100, width: 900, height: 700)), "moved, not resized")
    check(!Geometry.isSidebarEdgeDrag(.left, from: s, to: CGRect(x: 200, y: 100, width: 950, height: 700)), "right edge isn't the left sidebar's")
    check(Geometry.isSidebarEdgeDrag(.right, from: s, to: CGRect(x: 200, y: 100, width: 950, height: 700)), "right edge dragged")
    check(!Geometry.isSidebarEdgeDrag(.right, from: s, to: CGRect(x: 200, y: 50, width: 950, height: 750)), "a corner drag isn't the edge")
}

// MARK: Geometry.isCovered

do {
    let tabs = CGRect(x: 0, y: 34, width: 68, height: 900)
    check(!Geometry.isCovered(tabs, by: []), "nothing in front")
    check(!Geometry.isCovered(tabs, by: [CGRect(x: 105, y: 0, width: 1000, height: 1000)]), "a window beside the tabs")
    check(!Geometry.isCovered(tabs, by: [CGRect(x: 50, y: 0, width: 1000, height: 1000)]), "a sliver (≈26%) doesn't hide them")
    check(Geometry.isCovered(tabs, by: [CGRect(x: 30, y: 0, width: 1000, height: 1000)]), "over half does")
    check(!Geometry.isCovered(.zero, by: [tabs]), "an empty region is never covered")

    // An ungrouped window beside the strip: whether the tabs are covered can't depend on the hover expansion.
    for placement in [TabPlacement.left, .right] {
        let left = placement == .left
        let other = CGRect(x: left ? 52 : 0, y: 34, width: 1418, height: 922)
        let open = CGRect(x: left ? 0 : 1470 - sidebarExpanded, y: 33, width: sidebarExpanded, height: 924)
        let strip = Geometry.restingStrip(open, placement, width: 52 + windowCorner)
        check(strip == CGRect(x: left ? 0 : 1402, y: 33, width: 68, height: 924), "\(placement): the strip's outer edge stays put")
        check(Geometry.isCovered(open, by: [other]), "\(placement): the window covers most of the expanded sidebar")
        check(!Geometry.isCovered(strip, by: [other]), "\(placement): but not the strip")
        check(!Geometry.tabsCovered(panel: open, strip: strip, byGrouped: [], byLoose: [other]),
              "\(placement): a loose window beside the strip leaves the expanded sidebar open")
        check(Geometry.tabsCovered(panel: open, strip: strip, byGrouped: [other], byLoose: []),
              "\(placement): another group in its place hides the expanded sidebar")
        check(!Geometry.tabsCovered(panel: strip, strip: strip, byGrouped: [other], byLoose: [other]),
              "\(placement): at rest, neither beside the strip hides it")
        check(Geometry.isCovered(strip, by: [CGRect(x: 0, y: 34, width: 1470, height: 922)]), "\(placement): a window over both hides it")
    }
}

// MARK: BarFrame

func bar(_ p: TabPlacement, width: CGFloat = 160, shown: CGFloat? = nil, expanding: Bool = false,
         floats: Bool = false, autoHide: Bool = false, top: CGFloat? = screen.minY) -> BarFrame {
    BarFrame.compute(window: win, placement: p, sideWidth: width, shownWidth: shown ?? width, expanding: expanding,
                     floats: floats, autoHide: autoHide, visibleTop: top)
}

do {
    let b = bar(.top)
    check(!b.overlay, "top bar with room above isn't an overlay")
    same(b.panel.minY, win.minY - barHeight, "top bar sits right above the window")
    same(b.panel.height, barHeight + windowCorner, "top bar reaches over the window's corners")
    same(b.panel.minX, win.minX, "top bar lines up with the window")

    let noRoom = BarFrame.compute(window: CGRect(x: 0, y: screen.minY, width: 900, height: 700), placement: .top,
                                  sideWidth: 0, shownWidth: 0, expanding: false, floats: false, autoHide: false,
                                  visibleTop: screen.minY)
    check(noRoom.overlay, "no room above → the bar floats over the window")
    check(bar(.top, autoHide: true).overlay, "Auto-Hide → the bar floats")
    same(bar(.top, autoHide: true).radius, barHeight / 2, "the floating top bar is a pill")

    let l = bar(.left, width: 52)
    check(!l.overlay, "docked sidebar isn't an overlay")
    same(l.panel.minX, win.minX - 52, "a docked left sidebar starts its width left of the window")
    same(l.panel.width, 52 + windowCorner, "plus the corner fill")
    same(l.panel.height, win.height + 2 * windowOutline, "as tall as the window with its outline")
    same(l.panel.minY, win.minY - windowOutline, "its top lines up with the window's outline")
    same(l.glassShown.minX, 0, "left: the glass starts at the panel's outer edge")

    let r = bar(.right, width: 160)
    same(r.panel.maxX, win.maxX + 160, "a docked right sidebar ends its width right of the window")
    same(r.panel.minX, win.maxX - windowCorner, "and reaches over the window's edge")
    same(r.glassShown.minX, -BarFrame.squareOverrun, "right: the glass runs past the window-side edge")

    let e = bar(.left, width: 52, shown: sidebarExpanded, expanding: true)
    same(e.panel.minX, win.minX - 52, "expanding keeps the outer edge")
    same(e.panel.width, sidebarExpanded, "expanded: as wide as it shows, no corner fill")

    let f = bar(.right, floats: true)
    check(f.overlay, "a floating sidebar is an overlay")
    same(f.panel.maxX, win.maxX, "a floating right sidebar sits inside the window's edge")
    check(f.glassHidden.minX >= f.panel.width, "hidden glass is parked past the panel's edge")
}

// MARK: Saved groups (Sources/Saved.swift)

do {
    func decode<T: Decodable>(_ type: T.Type, _ json: String) -> T? { try? JSONDecoder().decode(T.self, from: Data(json.utf8)) }
    let always = { (_: SavedTab) in true }

    // A save from main's build (no tabs): one tab per member, no window, the same active app and split.
    let old = """
    {"title":"Messaging","id":"773EBF29-C6CE-48A9-B4A2-E67A1FDF7369","members":["a","b","c"],"active":1,
     "frame":[[-1418,158],[1418,922]],"placement":"left","sidebarWidth":52,"symbol":"bubble.left.and.bubble.right",
     "split":["c","a"],"ratio":0.4}
    """
    if let g = decode(SavedGroup.self, old) {
        let r = g.restore(sameRun: always)
        check(r.tabs.map(\.bid) == ["a", "b", "c"], "old save: a tab per member, in order")
        check(r.tabs.allSatisfy { $0.wid == nil && $0.title == nil }, "old save: tabs have no window yet")
        check(Set(r.tabs.map(\.id)).count == 3, "old save: every tab gets its own id")
        check(r.active == 1, "old save: the active app's tab is active")
        check(r.split == [r.tabs[2].id, r.tabs[0].id], "old save: the split's apps become its tabs")
    } else { check(false, "main's save format decodes") }
    if let g = decode(SavedGroup.self, #"{"id":"773EBF29-C6CE-48A9-B4A2-E67A1FDF7369","members":["a","b"],"active":7}"#) {
        check(g.restore(sameRun: always).active == 1, "an active index past the end goes to the last tab")
        check(g.restore(sameRun: always).split == nil, "no split saved, none restored")
    } else { check(false, "a minimal old save decodes") }

    // A save with tabs: they come back as saved, and main's build can still read it.
    let launched = Date(timeIntervalSinceReferenceDate: 819092432.911824)
    let ta = SavedTab(id: UUID(), bid: "a", wid: 44201, pid: 47869, launchDate: launched, title: "general - Discord")
    let tb = SavedTab(id: UUID(), bid: "b", wid: 1234, pid: 500, launchDate: launched, title: nil)
    var new = SavedGroup(title: nil, id: UUID(), members: ["a", "b"], active: 1, frame: CGRect(x: 1, y: 2, width: 3, height: 4),
                         split: ["a", "b"], ratio: 0.5, placement: nil, sidebarWidth: 160, symbol: nil,
                         tabs: [ta, tb], activeTab: tb.id, splitTabs: [ta.id, tb.id])
    if let data = try? JSONEncoder().encode(new), let back = try? JSONDecoder().decode(SavedGroup.self, from: data) {
        check(back.tabs == [ta, tb], "tabs round-trip (window number, pid, launch date and title)")
        check(back.tabs?.first?.launchDate == launched, "a launch date comes back exactly (window numbers are matched on it)")
        let r = back.restore(sameRun: always)
        check(r.tabs.map(\.id) == [ta.id, tb.id] && r.active == 1 && r.split == [ta.id, tb.id], "tabs, active tab and split restore by id")
        let other = back.restore { $0.pid == 47869 }
        check(other.tabs[0].wid == 44201 && other.tabs[1].wid == nil, "a window number is dropped once its app isn't the same run")
        // What main's build decodes (its SavedGroup, before window tabs).
        struct MainSavedGroup: Decodable { var title: String?; var id: UUID; var members: [String]; var active: Int; var frame: CGRect?
                                           var split: [String]?; var ratio: Double?; var placement: String?; var sidebarWidth: Double?; var symbol: String? }
        let main = try? JSONDecoder().decode(MainSavedGroup.self, from: data)
        check(main?.members == ["a", "b"] && main?.active == 1 && main?.split == ["a", "b"] && main?.sidebarWidth == 160,
              "main's build still reads the members, active app and split")
    } else { check(false, "a save with tabs round-trips") }
    var sameApp = new
    let secondWindow = SavedTab(id: tb.id, bid: ta.bid, wid: 44214, pid: ta.pid, launchDate: launched, title: "Stream")
    sameApp.tabs = [ta, secondWindow]
    sameApp.members = [ta.bid]
    sameApp.active = 0
    sameApp.split = nil
    if let data = try? JSONEncoder().encode(sameApp), let back = try? JSONDecoder().decode(SavedGroup.self, from: data) {
        let restored = back.restore(sameRun: always)
        check(back.split == nil && restored.tabs == [ta, secondWindow] && restored.active == 1 &&
              restored.split == [ta.id, secondWindow.id], "a same-app split restores both window identities")
    } else { check(false, "a saved same-app split round-trips") }
    new.activeTab = UUID()          // a tab id that's gone: fall back to the active app
    check(new.restore(sameRun: always).active == 1, "an unknown active tab falls back to the active app")
}

do {
    func eligible(_ role: String? = "AXWindow", _ subrole: String? = "AXStandardWindow",
                  hidden: Bool = false, resizable: Bool = true, minimize: Bool = true,
                  size: CGSize = CGSize(width: 300, height: 200)) -> Bool {
        WindowTabs.accepts(role: role, subrole: subrole, hidden: hidden, resizable: resizable,
                           hasMinimizeButton: minimize, size: size)
    }
    check(eligible(), "a resizable standard window qualifies at the minimum size")
    check(eligible("AXWindow", nil), "a window without a subrole can qualify")
    check(eligible("AXWindow", "AXDialog", hidden: true), "a hidden app's dialog can qualify")
    check(!eligible("AXWindow", "AXDialog"), "a visible dialog is skipped")
    check(!eligible("AXWindow", "AXDialog", hidden: true, minimize: false), "a hidden dialog needs a minimize button")
    check(!eligible("AXSheet"), "sheets are skipped")
    check(!eligible(resizable: false), "fixed-size windows are skipped")
    check(!eligible(size: CGSize(width: 299, height: 200)), "narrow windows are skipped")
    check(!eligible(size: CGSize(width: 300, height: 199)), "short windows are skipped")

    let a = UUID(), b = UUID(), c = UUID(), other = UUID()
    check(WindowTabs.destination(in: [a, b, c], lastFocused: c, front: b) == c, "last-focused member wins")
    check(WindowTabs.destination(in: [a, b, c], lastFocused: other, front: b) == b, "front member is the fallback")
    check(WindowTabs.destination(in: [a, b, c], lastFocused: nil, front: other) == a, "first member is the last fallback")
    check(WindowTabs.destination(in: [], lastFocused: a, front: b) == nil, "ungrouped apps have no destination")
    check(WindowTabs.insertionIndex(for: "a", in: ["a", "b", "a", "c"]) == 3, "new tab goes after the app's last tab")
    check(WindowTabs.insertionIndex(for: "b", in: ["a", "b"]) == 2, "an app at the end stays adjacent")

    let presence: [UInt32: Bool] = [1: true, 2: false]
    check(!WindowTabs.isMissing(nil, from: presence), "a waiting tab has no window to close")
    check(!WindowTabs.isMissing(1, from: nil), "a failed server lookup cannot confirm a close")
    check(!WindowTabs.isMissing(1, from: presence), "an on-screen window is present")
    check(!WindowTabs.isMissing(2, from: presence), "an off-screen window is present")
    check(WindowTabs.isMissing(3, from: presence), "the server confirms the numbered window is gone")
    check(!WindowTabs.canVerifyRetainedClose(hidden: true, minimized: false, space: 5, activeSpace: 5),
          "a hidden app may lose its AX element while its window remains open")
    check(!WindowTabs.canVerifyRetainedClose(hidden: false, minimized: true, space: 5, activeSpace: 5),
          "a minimized window stays grouped")
    check(!WindowTabs.canVerifyRetainedClose(hidden: false, minimized: false, space: 848, activeSpace: 5),
          "a window on another Space or display stays grouped")
    check(!WindowTabs.canVerifyRetainedClose(hidden: false, minimized: false, space: nil, activeSpace: 5),
          "unknown Space cannot confirm a retained close")
    check(WindowTabs.canVerifyRetainedClose(hidden: false, minimized: false, space: 5, activeSpace: 5),
          "a retained window on the active Space is eligible for AX confirmation")
}

let sharedNativeFrame = CGRect(x: 100, y: 100, width: 400, height: 300)
let otherNativeFrame = sharedNativeFrame.offsetBy(dx: 29, dy: 29)
let nativeSet = WindowTabs.NativeSelection(wid: 12, otherTitles: ["Document A", "Untitled"], frame: sharedNativeFrame)
let otherNativeSet = WindowTabs.NativeSelection(wid: 23, otherTitles: ["Document B", "Untitled"], frame: otherNativeFrame)
let nativeSets = [nativeSet, otherNativeSet]
let ambiguousTitle = WindowTabs.nativeSelections(title: "Untitled", in: nativeSets)
check(WindowTabs.nativeSelection(from: WindowTabs.nativeSelections(title: "Document A", in: nativeSets)) == 12,
      "an unlisted saved document can recover its tab set's selected window")
check(WindowTabs.nativeSelection(from: ambiguousTitle) == nil,
      "same titles in different tab sets cannot identify a window")
check(WindowTabs.nativeSelection(from: ambiguousTitle, formerFrame: otherNativeFrame) == 23,
      "the former window's frame can distinguish multiple tab sets with the same title")
check(WindowTabs.nativeSelections(title: nil, in: nativeSets).isEmpty,
      "a missing title cannot match arbitrary native tabs")
check(WindowTabs.nativeOwner(selected: 23, previous: 12, active: 12, merged: [12, 44]) == 23,
      "when grouped windows merge, the selected window keeps its Huddle owner")
check(WindowTabs.nativeOwner(selected: nil, previous: 12, active: 44, merged: [12, 44]) == 12,
      "a stable native bar keeps its owner when a new document becomes selected")
check(WindowTabs.remainingNativeWindow(old: sharedNativeFrame,
      candidates: [(12, sharedNativeFrame), (23, sharedNativeFrame.offsetBy(dx: 29, dy: 29))]) == 12,
      "the tab set stays with the window that stayed in the shared frame after a detach")
check(WindowTabs.remainingNativeWindow(old: sharedNativeFrame,
      candidates: [(12, sharedNativeFrame), (23, sharedNativeFrame)]) == nil,
      "identically placed windows do not establish which one belonged to a vanished tab set")

let appPositions = WindowTabs.appPositions(in: ["a", "b", "a", "a", "c", "b"])
check(appPositions.map(\.count) == [3, 2, 3, 3, 1, 2], "tab label mode counts each app's windows")
check(appPositions.map(\.iconNumber) == [nil, nil, 2, 3, nil, 2], "icons number only the second and later windows of each app")
check(appPositions.map(\.showsUnreadBadge) == [true, true, false, false, true, false], "unread badges belong to each app's first tab")
check(WindowTabs.appPositions(in: ["a"]).first?.showsUnreadBadge == true, "an app gets a fresh first tab in another group")
check(WindowTabs.appPositions(in: []).isEmpty, "an empty group has no label or badge positions")

for sibling in [false, true] {
    for otherGroup in [false, true] {
        for freedWindow in [false, true] {
            let expected: WindowTabs.PutAway = sibling ? .stack : (otherGroup || freedWindow ? .minimize : .hideApp)
            check(WindowTabs.putAway(showsSibling: sibling, showsOtherGroup: otherGroup,
                                     showsFreedWindow: freedWindow) == expected,
                  "put-away table: sibling \(sibling), other group \(otherGroup), freed \(freedWindow)")
        }
    }
}

check([0, 1, 2].map { WindowTabs.step(from: $0, by: 1, count: 3) } == [1, 2, 0], "next tab, around the end")
check([0, 1, 2].map { WindowTabs.step(from: $0, by: -1, count: 3) } == [2, 0, 1], "previous tab, around the start")

for answered in [false, true] {
    for window in [false, true] {
        for waiting in [false, true] {
            for server in [false, true] {
                check(WindowTabs.canOpenWindow(answered: answered, hasWindow: window, hasWaitingTab: waiting,
                                               hasServerWindow: server) == (answered && !window && !waiting && !server),
                      "open a new window: answered \(answered), window \(window), waiting tab \(waiting), server \(server)")
            }
        }
    }
}
do {
    var asked = false
    func server() -> Bool { asked = true; return false }
    _ = WindowTabs.canOpenWindow(answered: true, hasWindow: true, hasWaitingTab: false, hasServerWindow: server())
    check(!asked, "the window server isn't asked about an app that has a window")
}

do {
    let launch = Date(timeIntervalSince1970: 1_000)
    let freed = SavedFreedWindow(wid: 42, bid: "com.example.app", pid: 123, launchDate: launch)
    let restored = try! JSONDecoder().decode(SavedFreedWindow.self, from: JSONEncoder().encode(freed))
    check(restored == freed, "freed window round-trips with its window number and app run")
    check(restored.matches(pid: 123, launchDate: launch), "same process run retains its freed window")
    check(!restored.matches(pid: 124, launchDate: launch), "a different PID cannot reclaim a freed window")
    check(!restored.matches(pid: 123, launchDate: launch.addingTimeInterval(1)), "a reused PID cannot reclaim a freed window")
    check(!restored.matches(pid: 123, launchDate: nil), "a missing launch date cannot match a freed window")
}

do {
    let launch = Date(timeIntervalSinceReferenceDate: 100)
    let chat = SavedTab(id: UUID(), bid: "discord", wid: 1, pid: 23, launchDate: launch, title: "Chat")
    let stream = SavedTab(id: UUID(), bid: "discord", wid: 2, pid: 23, launchDate: launch, title: "Stream — Discord")
    let missing = SavedTab(id: UUID(), bid: "discord", title: "Missing")
    let windows: [TabRestore.Window] = [.init(wid: 2, title: "Chat"), .init(wid: 1, title: "Stream"),
                                        .init(wid: 3, title: "Another window")]
    func match(_ tabs: [SavedTab], _ windows: [TabRestore.Window], pid: pid_t = 23, date: Date? = nil,
               finalize: Bool = false, reserved: Set<CGWindowID> = [], bound: Bool = false,
               preferred: UUID? = nil) -> TabRestore.Result {
        TabRestore.match(tabs, windows: windows, pid: pid, launchDate: date, appName: "Discord",
                         reserved: reserved, finalize: finalize, hasBoundTab: bound, preferred: preferred)
    }

    let sameRun = match([chat, stream], windows, date: launch)
    check(sameRun.matches == [chat.id: 1, stream.id: 2] && sameRun.extras == [3],
          "restore gives matching window numbers priority over contradictory titles")
    let newRun = match([chat, stream], windows, date: launch.addingTimeInterval(1))
    check(newRun.matches == [chat.id: 2, stream.id: 1] && newRun.extras == [3],
          "restore falls back to exact and cleaned titles when launch date changes despite reused PID")
    check(match([chat, stream], windows, pid: 24, date: launch).matches == newRun.matches,
          "restore requires both PID and launch date")
    var oldIdentity = chat
    oldIdentity.launchDate = nil
    check(match([oldIdentity], windows).matches == [chat.id: 2],
          "a missing launch date does not let restore trust a window number")

    let sameCleanedTitle = SavedTab(id: UUID(), bid: "discord", title: "Chat | Discord")
    let exactFirst = match([sameCleanedTitle, chat], [.init(wid: 10, title: "Chat")])
    check(exactFirst.matches == [chat.id: 10], "restore runs all exact title matches before cleaned matches")

    let early = match([chat, stream, missing], [.init(wid: 2, title: "Chat"), .init(wid: 4, title: "Discord Popout")])
    check(early.matches == [chat.id: 2] && early.extras.isEmpty && early.drops.isEmpty,
          "an unsettled window waits for its title and waiting tabs survive the grace")
    let retitled = match([stream, missing], [.init(wid: 4, title: "Stream")], bound: true)
    check(retitled.matches == [stream.id: 4] && retitled.drops.isEmpty,
          "a title notification can finish a match during grace")
    let filled = match([stream, missing], [.init(wid: 4, title: "Different"), .init(wid: 5, title: "Another"),
                                           .init(wid: 6, title: "Extra")], finalize: true)
    check(filled.matches == [stream.id: 4, missing.id: 5] && filled.extras == [6] && filled.drops.isEmpty,
          "the deadline fills tabs and inserts extra windows in order")
    let legacy = SavedTab(id: UUID(), bid: "discord")
    let legacyResult = match([legacy], windows)
    check(legacyResult.matches == [legacy.id: 2] && legacyResult.extras == [1, 3],
          "an untitled legacy member fills from enumeration order with remaining windows as extras")
    let dropped = match([stream, missing], [.init(wid: 4, title: "Stream")], finalize: true)
    check(dropped.matches == [stream.id: 4] && dropped.drops == [missing.id],
          "only the unmatched saved tab is dropped when a window bound")
    check(match([stream, missing], [], finalize: true, preferred: missing.id).drops == [stream.id],
          "the selected waiting tab survives when its running app has no window")
    check(match([missing], [], finalize: true, bound: true).drops == [missing.id],
          "a bound window lets the last unmatched tab drop")
    let offSpace = match([chat, missing], [], date: launch, finalize: true, reserved: [1])
    check(offSpace.matches.isEmpty && offSpace.drops == [missing.id],
          "a live same-run window that AX cannot reach stays reserved across the grace deadline")

    var grace = RestoreGrace(duration: 10)
    check(!grace.expired(at: 500, locked: true) && grace.timeLeft(at: 500) == 10,
          "starting while locked leaves the full grace for unlock")
    grace.resume(at: 500)
    grace.pause(at: 503)
    check(!grace.expired(at: 630, locked: true) && grace.timeLeft(at: 630) == 7,
          "a lock in the middle of grace stops the countdown")
    grace.resume(at: 630)
    check(!grace.expired(at: 636, locked: false) && !grace.expired(at: 637, locked: true) &&
          grace.expired(at: 637, locked: false), "only unlocked time can reach the drop deadline")
}

// MARK: Departure: apps that quit

for hidden in [false, true] {
    for minimized in [false, true] {
        for open in [nil, false, true] as [Bool?] {
            check(Departure.lostFrontByClosing(windowOpen: open, appHidden: hidden, minimized: minimized)
                    == (open == false && !hidden && !minimized),
                  "lost the front by closing: open \(String(describing: open)), hidden \(hidden), minimized \(minimized)")
        }
    }
}

do {
    let left = Date(timeIntervalSince1970: 10_000)
    func back(_ after: TimeInterval, _ old: String? = "1.0 1", _ new: String? = "1.0 1") -> Bool {
        Departure.returns(left: left, launched: left.addingTimeInterval(after), within: 120, oldVersion: old, newVersion: new)
    }
    check(back(0.3) && back(120), "back within 2 minutes")
    check(!back(121), "back later, same version: stays gone")
    check(back(86_400, "1.0 1", "1.0 2"), "back a day later with a new build")
    check(!back(86_400, nil, "1.0 2") && !back(86_400, "1.0 1", nil) && !back(86_400, nil, nil),
          "an unknown version isn't a new one")
    check(back(-1), "the new process launched before the old one was gone")
    check(!back(-3_600) && !back(-3_600, "1", "2"), "a second copy that was already running isn't the app coming back")
}

do {
    let id = (0..<6).map { _ in UUID() }
    let a = id[0], b = id[1], c = id[2], d = id[3], new = id[4]
    func order(_ now: [UUID], _ back: Set<UUID>, _ old: [UUID]) -> [UUID] { Departure.order(now, returning: back, as: old) }
    check(order([a, c], [b], [a, b, c]) == [a, b, c], "back in the middle")
    check(order([b, c], [a], [a, b, c]) == [a, b, c], "back at the start")
    check(order([a, b], [c], [a, b, c]) == [a, b, c], "back at the end")
    check(order([], [a, b], [a, b]) == [a, b], "back into an empty group")
    check(order([c, a], [b], [a, b, c]) == [c, a, b], "tabs reordered meanwhile: after the one it followed")
    check(order([a, new, c], [b], [a, b, c]) == [a, b, new, c], "a tab added meanwhile")
    check(order([new], [a], [a, b]) == [new, a], "none of its neighbours left: at the end")
    check(order([c], [a, b, d], [a, b, c, d]) == [a, b, c, d], "several tabs of one app")
    check(order([a, b], [b], [a, b]) == [a, b], "a tab that's there isn't added twice")
    check(order(order([c], [a], [a, b, c]), [b], [b, c]) == [a, b, c], "two apps that quit one after the other")

    func tab(_ i: UUID, _ bid: String) -> SavedTab {
        SavedTab(id: i, bid: bid, wid: 7, pid: 9, launchDate: Date(timeIntervalSince1970: 1), title: "T")
    }
    func group(_ tabs: [SavedTab], active: UUID?, split: [UUID]? = nil) -> SavedGroup {
        SavedGroup(id: d, members: [], active: 0, ratio: split == nil ? nil : 0.3, tabs: tabs, activeTab: active, splitTabs: split)
    }
    let whole = group([tab(a, "x"), tab(b, "y"), tab(c, "x")], active: a, split: [a, b])
    check(SavedPlace(whole, leaving: [new]) == nil, "a group the app isn't in has no place for it")
    let first = SavedPlace(whole, leaving: [a])!
    check(first.order == [a, b, c] && first.active == a && first.split == [a, b] && first.ratio == 0.3, "a place keeps order, active and split")
    check(first.tabs == [SavedTab(id: a, bid: "x", title: "T")], "a place drops the ended run's window number")
    let other = SavedPlace(whole, leaving: [c])!
    check(other.active == nil && other.split == nil, "another tab's selection and split aren't the leaving tab's")
    // Its windows close one by one, then it quits.
    let merged = SavedPlace.merged([first, SavedPlace(group([tab(b, "y"), tab(c, "x")], active: c), leaving: [c])!])
    check(merged.count == 1 && merged[0].order == [a, b, c] && merged[0].tabs.map(\.id) == [a, c]
          && merged[0].active == a && merged[0].split == [a, b], "closed one by one: as before the first closed")

    let departure = SavedDeparture(bid: "x", left: Date(timeIntervalSince1970: 5), version: "1", places: merged)
    check(SavedDeparture.load(try! JSONEncoder().encode([departure])) == [departure], "a departure round-trips")
    check(SavedDeparture.load(nil).isEmpty && SavedDeparture.load(Data("nope".utf8)).isEmpty
          && SavedDeparture.load(Data("[{\"bid\":1}]".utf8)).isEmpty, "bad or missing departures load as empty")
}

// MARK: Geometry.seamPill / noticeFrame (split controls)

do {
    let pill = CGSize(width: 40, height: 18)
    // Top bar (container coordinates, y up): tabs 160 wide, 2 pt apart, 3 pt above the bar's bottom at y 16.
    let bounds = CGRect(x: 0, y: 0, width: 900, height: 66)
    let l = CGRect(x: 100, y: 19, width: 160, height: 30), r = CGRect(x: 262, y: 19, width: 160, height: 30)
    let top = Geometry.seamPill(l, r, vertical: false, buttonColumnX: 0, barBottom: 16, size: pill, in: bounds)
    same(top, CGRect(x: 241, y: 7, width: 40, height: 18), "top pill: centred on the seam, half below the bar")
    same(Geometry.seamPill(r, l, vertical: false, buttonColumnX: 0, barBottom: 16, size: pill, in: bounds), top,
         "top pill: either order of the pair")
    check(top.maxY <= l.minY + 7, "top pill stays under the tabs' hover buttons (7 pt up from a tab's bottom)")
    // Floating (Auto-Hide) bar: no room below, so it stays inside the panel.
    let floating = Geometry.seamPill(l.offsetBy(dx: 0, dy: -16), r.offsetBy(dx: 0, dy: -16), vertical: false,
                                     buttonColumnX: 0, barBottom: 0, size: pill, in: CGRect(x: 0, y: 0, width: 900, height: 40))
    check(floating.minY >= 0, "floating top bar: the pill stays inside the panel: \(floating)")
    // Sidebar rows 40 tall, 2 pt apart (y up: the first row is higher).
    let upper = CGRect(x: 6, y: 300, width: 146, height: 40), lower = CGRect(x: 6, y: 258, width: 146, height: 40)
    let side = Geometry.seamPill(lower, upper, vertical: true, buttonColumnX: 130, barBottom: 0, size: pill,
                                 in: CGRect(x: 0, y: 0, width: 176, height: 900))
    same(side, CGRect(x: 110, y: 290, width: 40, height: 18), "sidebar pill: on the line between the rows, in the button column")
    check(side.maxY <= upper.minY + 12 && side.minY >= lower.maxY - 12, "sidebar pill leaves the rows' centred buttons clear")
    check(side.maxX <= upper.maxX, "sidebar pill stays inside the rows (off the window's resize edge)")

    // The notice: under the tab (top), beside the row (sidebars), on screen.
    let scr = CGRect(x: 0, y: 0, width: 1470, height: 923), size = CGSize(width: 260, height: 28)
    let tab = CGRect(x: 600, y: 860, width: 160, height: 30)
    same(Geometry.noticeFrame(anchor: tab, size: size, placement: .top, window: nil, screen: scr),
         CGRect(x: 550, y: 816, width: 260, height: 28), "notice: under the tab, centred, clear of the pill")
    let row = CGRect(x: 6, y: 500, width: 146, height: 40)
    let win = CGRect(x: 58, y: 40, width: 1000, height: 800)
    same(Geometry.noticeFrame(anchor: row, size: size, placement: .left, window: win, screen: scr),
         CGRect(x: 428, y: 506, width: 260, height: 28), "notice: level with a left sidebar's row, centred over the window")
    check(Geometry.noticeFrame(anchor: row, size: size, placement: .left, window: win, screen: scr).minX >= 6 + 202 + 20,
          "notice clears a hover-expanded strip (202 pt)")
    same(Geometry.noticeFrame(anchor: row, size: size, placement: .left, window: nil, screen: scr),
         CGRect(x: 176, y: 506, width: 260, height: 28), "notice: no window known, well clear of the row")
    let rrow = CGRect(x: 1318, y: 500, width: 146, height: 40)
    same(Geometry.noticeFrame(anchor: rrow, size: size, placement: .right, window: CGRect(x: 312, y: 40, width: 1000, height: 800), screen: scr),
         CGRect(x: 682, y: 506, width: 260, height: 28), "notice: level with a right sidebar's row, centred over the window")
    let edge = Geometry.noticeFrame(anchor: CGRect(x: 1400, y: 2, width: 60, height: 20), size: size, placement: .top, window: nil, screen: scr)
    check(scr.contains(edge), "notice stays on screen: \(edge)")
}

// MARK: SidebarLayout (container coordinates, y up)

do {
    func side(width: CGFloat, height: CGFloat = 800, _ p: TabPlacement = .left, tabs: Int = 3, name: Bool = true,
              expanding: Bool = false, switcher: Int = 0) -> SidebarLayout {
        let x: CGFloat = p == .right ? 400 - width : 0
        return SidebarLayout.compute(area: CGRect(x: x, y: 0, width: width, height: height), placement: p, tabCount: tabs,
                                     hasName: name, expanding: expanding, switcherCount: switcher, sizeButtonCount: 2,
                                     headerWidths: (groups: 40, size: 45.5), gap: 2)
    }

    // A wide sidebar with a name: the name on top, then rows 40 tall and 2 apart, then "Add Window".
    let wide = side(width: 160)
    check(!wide.iconOnly && wide.showsSubtitles && wide.iconStrip == 0, "160 pt: names and titles")
    same(wide.name ?? .null, CGRect(x: 6, y: 764, width: 146, height: 28), "wide: the name at the top")
    same(wide.tabsTop, 760, "wide: rows start under the name")
    same(wide.slot(0), CGRect(x: 6, y: 720, width: 146, height: 40), "wide: first row")
    same(wide.slot(2), CGRect(x: 6, y: 636, width: 146, height: 40), "wide: third row")
    same(wide.add, CGRect(x: 6, y: 594, width: 146, height: 40), "wide: Add Window under the rows, as tall as one")
    check(wide.nameDivider == nil, "wide: no line under the rows")
    // The width buttons: a vertical list of full-width rows, under a line carrying the "Tab Size" header.
    same(wide.sizeButtons[0], CGRect(x: 6, y: 38, width: 146, height: 28), "wide: Compact on top, a full row")
    same(wide.sizeButtons[1], CGRect(x: 6, y: 8, width: 146, height: 28), "wide: Wide under it")
    same(wide.sizeHeader ?? .null, CGRect(x: 12, y: 69, width: 46, height: 11), "wide: Tab Size header on the line")
    same(wide.sizeDivider, CGRect(x: 62, y: 74, width: 84, height: 1), "wide: the line runs on after the header")
    check(wide.groupsHeader == nil && wide.switcher.isEmpty && wide.switcherDivider == nil,
          "wide: nothing for a switcher without one")
    check(!side(width: 130).showsSubtitles && !side(width: 130).iconOnly, "130 pt: names without titles")
    check(side(width: 160, name: false).name == nil && side(width: 160, name: false).tabsTop == 792, "no name: rows start at the top")

    // A switcher: stacked above the width buttons like them, under its own line and header.
    let sw = side(width: 160, switcher: 3)
    same(sw.switcher[0], CGRect(x: 6, y: 143, width: 146, height: 28), "wide switcher: first group on top, a full row")
    same(sw.switcher[2], CGRect(x: 6, y: 83, width: 146, height: 28), "wide switcher: stacked")
    same(sw.switcherDivider ?? .null, CGRect(x: 56, y: 179, width: 90, height: 1), "wide switcher: line above, after the header")
    same(sw.groupsHeader ?? .null, CGRect(x: 12, y: 174, width: 40, height: 11), "wide switcher: Groups header on the line")
    same(sw.sizeDivider, wide.sizeDivider, "wide switcher: the width buttons' line stays put")
    for (header, line) in [(sw.groupsHeader!, sw.switcherDivider!), (sw.sizeHeader!, sw.sizeDivider)] {
        same(header.midY, line.midY, "header and line share a midline")
        check(line.minX >= header.maxX, "the line starts after the header")
    }
    // Many groups still stack at 28 pt; the tab rows shrink, never under 30 pt.
    let seven = side(width: 160, height: 600, tabs: 5, switcher: 7)
    check(seven.switcher.allSatisfy { $0.height == 28 && $0.width == 146 }, "7 groups: full rows, 28 pt")
    same(seven.switcher[0].minY - seven.switcher[1].minY, 30, "7 groups: 2 pt apart")
    check(seven.rowH < 40 && seven.rowH >= 30, "7 groups: tab rows shrink, not under 30 pt (\(seven.rowH))")
    check(seven.add.minY > seven.switcherDivider!.maxY, "7 groups: Add Window stays above the switcher's line")
    same(side(width: 160, height: 600, tabs: 14, switcher: 7).rowH, 30, "7 groups and 14 tabs: rows stop at 30 pt")

    // The icons-only strip: rows keep the strip's size at the outer edge, buttons stacked, no headers or name.
    for p in [TabPlacement.left, .right] {
        let strip = side(width: 52, p, switcher: 2)
        let x0: CGFloat = p == .right ? 348 : 0
        check(strip.iconOnly && strip.name == nil && strip.sizeHeader == nil && strip.groupsHeader == nil, "strip \(p): icons only")
        same(strip.slot(0), CGRect(x: x0 + (p == .left ? 6 : 8), y: 752, width: 38, height: 40), "strip \(p): first row")
        same(strip.sizeButtons[0], CGRect(x: x0 + (p == .left ? 11 : 13), y: 38, width: 28, height: 28), "strip \(p): width buttons stacked")
        same(strip.sizeButtons[1].minY, 8, "strip \(p): second width button at the bottom")
        same(strip.switcher[0], CGRect(x: x0 + (p == .left ? 11 : 13), y: 113, width: 28, height: 28), "strip \(p): switcher stacked")
        same(strip.switcherDivider ?? .null, CGRect(x: x0 + (p == .left ? 15 : 17), y: 149, width: 20, height: 1), "strip \(p): short line above")
        same(strip.sizeDivider, CGRect(x: x0 + (p == .left ? 15 : 17), y: 74, width: 20, height: 1), "strip \(p): short line over the width buttons")
        // Expanded: the same rows, only wider; the icons-only rows' squares sit in them.
        let ex = side(width: sidebarExpanded, p, expanding: true, switcher: 2)
        for (e, s) in zip(ex.sizeButtons + ex.switcher, strip.sizeButtons + strip.switcher) {
            check(e.minY == s.minY && e.height == s.height, "expanded \(p): footer row at the strip's height (\(e) vs \(s))")
            check(e.minX <= s.minX && e.maxX >= s.maxX && e.width == ex.rowW, "expanded \(p): footer row spans the row")
        }
        same(ex.sizeDivider.midY, strip.sizeDivider.midY, "expanded \(p): the lines stay put")
        same(ex.switcherDivider!.midY, strip.switcherDivider!.midY, "expanded \(p): the lines stay put")
        check(ex.groupsHeader != nil && ex.sizeHeader != nil, "expanded \(p): headers on the lines")
        same(ex.sizeHeader!.minX, ex.rowX + 6, "expanded \(p): header at the row's left")
        // A wide sidebar: the same vertical list as expanded.
        let wideP = side(width: 160, p, switcher: 2)
        check(wideP.switcher.count == 2 && wideP.switcher[0].minY > wideP.switcher[1].minY
              && wideP.switcher[0].width == wideP.rowW && wideP.switcher[0].minX == wideP.rowX, "wide \(p): switcher a vertical list")
        same(wideP.switcher[1].minY, ex.switcher[1].minY, "wide \(p): same footer heights as expanded")
        // Dragged wider but still icons only: the rows stay strip-sized at the outer edge.
        let dragged = side(width: 100, p)
        same(dragged.slot(0), CGRect(x: (p == .right ? 300 : 0) + (p == .left ? 6 : 8 + 86 - 38), y: 752, width: 38, height: 40),
             "icons only at 100 pt \(p): row narrowed to the outer edge")
    }

    // Lots of tabs: rows shrink to fit, but never under 30 pt.
    let many = side(width: 160, height: 600, tabs: 14)
    same(many.rowH, 30, "14 tabs: rows shrink to fit")
    same(many.add.height, many.rowH, "14 tabs: Add Window shrinks with them")
    same(side(width: 160, height: 600, tabs: 40).rowH, 30, "40 tabs: rows stop at 30 pt")
    same(side(width: 160, height: 600, tabs: 12).rowH, 33, "12 tabs: rows a little shorter")

    // Expanded on hover: rows keep the strip's spots (no name above), the name moves below with a line.
    let ex = side(width: sidebarExpanded, tabs: 3, expanding: true, switcher: 2)
    let strip = side(width: 52, tabs: 3, switcher: 2)
    check(!ex.iconOnly && ex.iconStrip == 38, "expanded: wide rows, icons kept in the strip's column")
    same(ex.tabsTop, strip.tabsTop, "expanded: rows start where the strip's do")
    same(ex.rowH, strip.rowH, "expanded: rows as tall as the strip's")
    same(ex.nameDivider ?? .null, CGRect(x: 12, y: 619, width: ex.rowW - 12, height: 1), "expanded: a line under Add Window")
    same(ex.name ?? .null, CGRect(x: 6, y: 586, width: ex.rowW, height: 28), "expanded: the name below the line")
    // One group (no switcher): the width buttons still have their line; the rows keep the strip's spots.
    let lone = side(width: sidebarExpanded, tabs: 3, expanding: true), loneStrip = side(width: 52, tabs: 3)
    check(lone.switcherDivider == nil && lone.groupsHeader == nil && lone.sizeHeader != nil, "one group: just the Tab Size line")
    same(lone.sizeDivider.midY, loneStrip.sizeDivider.midY, "one group: the line in the strip's band")
    same(lone.tabsTop, loneStrip.tabsTop, "one group: rows start where the strip's do")
    let crowded = side(width: sidebarExpanded, height: 500, tabs: 10, expanding: true, switcher: 2)
    same(crowded.rowH, side(width: 52, height: 500, tabs: 10, switcher: 2).rowH,
         "expanded: rows shrink like the strip's (stacked buttons' height reserved)")
}

print(failures == 0 ? "All \(checks) checks passed." : "\(failures) of \(checks) checks failed.")
exit(failures == 0 ? 0 : 1)
