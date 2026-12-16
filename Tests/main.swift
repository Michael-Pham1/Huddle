// Tests for the pure layout code (Sources/Layout.swift). Run with ./test.sh.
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

print(failures == 0 ? "All \(checks) checks passed." : "\(failures) of \(checks) checks failed.")
exit(failures == 0 ? 0 : 1)
