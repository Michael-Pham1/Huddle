import Foundation

enum WindowTabs {
    struct NativeSelection {
        let wid: UInt32
        let otherTitles: [String]
        var frame: CGRect? = nil
    }

    /// AppKit's tab buttons expose document titles, but all report the selected window as AXWindow.
    /// Use the title only for a window absent from AXWindows, and only when it identifies one set.
    static func nativeSelections(title: String?, in sets: [NativeSelection]) -> [NativeSelection] {
        guard let title, !title.isEmpty else { return [] }
        return sets.filter { $0.otherTitles.contains(title) }
    }

    static func nativeSelection(from matches: [NativeSelection], formerFrame: CGRect? = nil) -> UInt32? {
        if matches.count == 1 { return matches.first?.wid }
        guard let formerFrame else { return nil }
        return remainingNativeWindow(old: formerFrame, candidates: matches.compactMap { match in
            match.frame.map { (match.wid, $0) }
        })
    }

    static func nativeOwner(selected: UInt32?, previous: UInt32?, active: UInt32?, merged: [UInt32]) -> UInt32? {
        selected ?? previous ?? active ?? merged.min()
    }

    /// When a set loses its tab bar, distinguish the window that stayed in the shared frame
    /// from the tab AppKit moved out of it.
    static func remainingNativeWindow<T>(old: CGRect, candidates: [(id: T, frame: CGRect)]) -> T? {
        let matches = candidates.filter { $0.frame == old }
        return matches.count == 1 ? matches.first?.id : nil
    }

    struct AppPosition {
        let number: Int
        let count: Int

        var showsUnreadBadge: Bool { number == 1 }
        var iconNumber: Int? { number > 1 ? number : nil }
    }

    static func appPositions(in bids: [String]) -> [AppPosition] {
        var counts: [String: Int] = [:]
        for bid in bids { counts[bid, default: 0] += 1 }
        var seen: [String: Int] = [:]
        return bids.map { bid in
            let number = seen[bid, default: 0] + 1
            seen[bid] = number
            return AppPosition(number: number, count: counts[bid, default: 0])
        }
    }

    enum PutAway { case hideApp, stack, minimize }

    static func putAway(showsSibling: Bool, showsOtherGroup: Bool, showsFreedWindow: Bool) -> PutAway {
        if showsSibling { return .stack }
        return showsOtherGroup || showsFreedWindow ? .minimize : .hideApp
    }

    /// The cached AX element can only corroborate a close where the window could be on screen.
    static func canVerifyRetainedClose(hidden: Bool, minimized: Bool, space: UInt64?, activeSpace: UInt64) -> Bool {
        !hidden && !minimized && space == activeSpace
    }

    static func isMissing(_ wid: UInt32?, from presence: [UInt32: Bool]?) -> Bool {
        guard let wid, let presence else { return false }
        return presence[wid] == nil
    }

    static func accepts(role: String?, subrole: String?, hidden: Bool, resizable: Bool,
                        hasMinimizeButton: Bool, size: CGSize) -> Bool {
        role == "AXWindow" &&
            (subrole == nil || subrole == "AXStandardWindow" || (hidden && subrole == "AXDialog")) &&
            resizable && hasMinimizeButton && size.width >= 300 && size.height >= 200
    }

    /// Whether Add Window offers to open a window for a running app. One that didn't answer may have windows,
    /// and one with a waiting tab opens from that tab. The window server is only asked if the rest passes.
    static func canOpenWindow(answered: Bool, hasWindow: Bool, hasWaitingTab: Bool,
                              hasServerWindow: @autoclosure () -> Bool) -> Bool {
        answered && !hasWindow && !hasWaitingTab && !hasServerWindow()
    }

    /// The previous or next of `count` items, around the ends.
    static func step(from i: Int, by step: Int, count n: Int) -> Int { ((i + step) % n + n) % n }

    /// Candidates are already restricted to groups with this app's tabs.
    static func destination(in groups: [UUID], lastFocused: UUID?, front: UUID?) -> UUID? {
        if let lastFocused, groups.contains(lastFocused) { return lastFocused }
        if let front, groups.contains(front) { return front }
        return groups.first
    }

    static func insertionIndex(for bid: String, in bids: [String]) -> Int {
        bids.lastIndex(of: bid).map { $0 + 1 } ?? bids.count
    }
}
