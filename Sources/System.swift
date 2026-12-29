// Huddle — group windows from different apps into one tabbed window.
//
// Each tab holds a window. The selected window fills the group's frame, and the bar
// sits above it. Other tabs are put away by hiding their app, stacking or minimizing.

import AppKit
import ApplicationServices

@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

@_silgen_name("CGSMainConnectionID") func CGSMainConnectionID() -> Int32
@_silgen_name("CGSGetActiveSpace") func CGSGetActiveSpace(_ cid: Int32) -> UInt64
@_silgen_name("CGSCopySpacesForWindows") func CGSCopySpacesForWindows(_ cid: Int32, _ mask: Int32, _ wids: CFArray) -> CFArray?
/// The on-screen window IDs, front to back, without each window's details: about 7× cheaper than
/// CGWindowListCopyWindowInfo (marked unavailable in Swift, so bound by name). The array holds the IDs
/// themselves, not CFNumbers.
@_silgen_name("CGWindowListCreate") func _CGWindowListCreate(_ option: UInt32, _ relativeTo: UInt32) -> Unmanaged<CFArray>?
@_silgen_name("CGSCopyManagedDisplaySpaces") func CGSCopyManagedDisplaySpaces(_ cid: Int32) -> CFArray?
@_silgen_name("CGSCopyWindowsWithOptionsAndTags")
func CGSCopyWindowsWithOptionsAndTags(_ cid: Int32, _ owner: UInt32, _ spaces: CFArray, _ options: UInt32,
                                      _ setTags: UnsafeMutablePointer<UInt64>, _ clearTags: UnsafeMutablePointer<UInt64>) -> CFArray?
@_silgen_name("CGSMoveWindowsToManagedSpace") func CGSMoveWindowsToManagedSpace(_ cid: Int32, _ wids: CFArray, _ space: UInt64)


/// Spaces (virtual desktops). The bar is pinned to the same Space as its group's window
/// so it slides in and out with it when you switch Spaces.
enum Spaces {
    static let cid = CGSMainConnectionID()
    static var active: UInt64 { CGSGetActiveSpace(cid) }
    static func of(_ wid: Int) -> UInt64? {
        (CGSCopySpacesForWindows(cid, 0x7, [wid] as CFArray) as? [UInt64])?.first
    }
    private typealias OrderedInFn = @convention(c) (Int32, CGWindowID, UnsafeMutablePointer<Bool>) -> Int32
    private static let orderedIn: OrderedInFn? = {
        guard let sky = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
              let f = dlsym(sky, "SLSWindowIsOrderedIn") else { return nil }
        return unsafeBitCast(f, to: OrderedInFn.self)
    }()
    /// Whether a window is open, on whichever Space. A closed one isn't, even if its app keeps it around, and
    /// neither is a hidden or minimized one. Nil if this macOS can't say.
    static func isOpen(_ wid: CGWindowID) -> Bool? {
        var open = false
        guard let orderedIn, orderedIn(cid, wid, &open) == 0 else { return nil }
        return open
    }
    /// Moves one of *our own* windows (the window server refuses this for other apps' windows).
    static func move(_ wid: Int, to space: UInt64) { CGSMoveWindowsToManagedSpace(cid, [wid] as CFArray, space) }

    /// The call behind the Dock's "Options → Assign To". Unlike moving a window, it works on other
    /// apps. Looked up at runtime so Huddle still launches if a macOS update removes it.
    private typealias AssignFn = @convention(c) (Int32, pid_t, UInt64) -> Int32
    private static let assign: AssignFn? = {
        guard let sky = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
              let f = dlsym(sky, "SLSProcessAssignToSpace") else { return nil }
        return unsafeBitCast(f, to: AssignFn.self)
    }()
    /// Moves all of an app's windows to `space` (also while it's hidden): assign the app to that
    /// Space, then back to "None", so no lasting assignment is left behind.
    static func moveApp(_ pid: pid_t, to space: UInt64) {
        guard let assign else { return }
        _ = assign(cid, pid, space)
        _ = assign(cid, pid, 0)
    }
    /// Fall back to the app's normal-sized windows when the selected window's Space is unavailable.
    static func ofApp(_ pid: pid_t) -> Set<UInt64> {
        guard let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else { return [] }
        var found = Set<UInt64>()
        for w in list where (w[kCGWindowOwnerPID as String] as? pid_t) == pid && (w[kCGWindowLayer as String] as? Int) == 0 {
            guard let id = w[kCGWindowNumber as String] as? Int, let b = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: b as CFDictionary), r.width >= 300, r.height >= 200,
                  let s = of(id) else { continue }
            found.insert(s)
        }
        return found
    }
    /// The apps with a normal-sized window open on any Space, or nil if the window server didn't answer.
    /// "Open" means ordered in: a closed window that its app keeps around still belongs to a Space (so `ofApp`
    /// counts it), and hidden and minimized windows aren't ordered in (Accessibility reports those).
    static func appsWithOpenWindows() -> Set<pid_t>? {
        guard let displays = CGSCopyManagedDisplaySpaces(cid) as? [[String: Any]] else { return nil }
        let spaces = displays.flatMap { $0["Spaces"] as? [[String: Any]] ?? [] }.compactMap { $0["id64"] as? NSNumber }
        let orderedIn: UInt32 = 0x2
        var set: UInt64 = 0, clear: UInt64 = 0
        guard !spaces.isEmpty,
              let ids = CGSCopyWindowsWithOptionsAndTags(cid, 0, spaces as CFArray, orderedIn, &set, &clear) as? [NSNumber],
              let windows = Screens.windowDescriptions(ids.map(\.uint32Value)) else { return nil }
        return Set(windows.compactMap { w in
            guard (w[kCGWindowLayer as String] as? Int) == 0, let b = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: b), r.width >= 300, r.height >= 200 else { return nil }
            return (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
        })
    }
}

// MARK: - Accessibility helpers

enum AX {
    static let primaryWindowAttributes = [kAXMainWindowAttribute, kAXFocusedWindowAttribute]
    static func copy(_ el: AXUIElement, _ name: String) -> CFTypeRef? { value(el, name).0 }
    static func value(_ el: AXUIElement, _ name: String) -> (CFTypeRef?, AXError) {
        var v: CFTypeRef?
        let error = read(el) { AXUIElementCopyAttributeValue(el, name as CFString, &v) }
        return (error == .success ? v : nil, error)
    }

    /// Apps that let a request run into `messagingTimeout`, and until when they aren't asked again. Without this,
    /// each of the several reads per refresh waited out its own limit, so a hung app still froze Huddle.
    private static var hung: [pid_t: TimeInterval] = [:]
    private static let hungPause: TimeInterval = 3

    static func isHung(_ pid: pid_t?) -> Bool {
        guard !hung.isEmpty, let pid, let until = hung[pid] else { return false }
        if ProcessInfo.processInfo.systemUptime < until { return true }
        hung[pid] = nil
        return false
    }
    /// Every read goes through here. A hung app's fail at once, like ones that time out.
    private static func read(_ el: AXUIElement, _ request: () -> AXError) -> AXError {
        if !hung.isEmpty, isHung(pid(of: el)) {
            attempt?.missed = true
            return .cannotComplete
        }
        let start = ProcessInfo.processInfo.systemUptime
        if let a = attempt {
            // One missed read already decides the attempt, so the rest aren't waited for.
            let wait = a.missed ? 0 : min(TimeInterval(a.limit), a.deadline - start)
            guard wait > 0.01 else {      // a sliver of a millisecond would count as 0, which means no limit of its own
                attempt?.missed = true
                return .cannotComplete
            }
            AXUIElementSetMessagingTimeout(el, Float(wait))
        }
        let error = request()
        if attempt != nil {
            AXUIElementSetMessagingTimeout(el, 0)       // back to `messagingTimeout`: the element may be kept
            if error == .cannotComplete { attempt?.missed = true }
        }
        let now = ProcessInfo.processInfo.systemUptime
        if error == .cannotComplete, now - start > TimeInterval(messagingTimeout) * 0.9, let pid = pid(of: el) {
            hung[pid] = now + hungPause
        }
        return error
    }

    private struct Attempt {
        let limit: Float
        let deadline: TimeInterval
        var missed = false
    }
    private static var attempt: Attempt?

    /// Runs `work` with every read in it limited to `limit`, and all of them to `deadline` (system uptime). Nil if the
    /// app missed any of them, so a partial answer can't pass for a window that's gone or has no title.
    static func attempt<T>(limit: Float, until deadline: TimeInterval = .infinity, _ work: () -> T) -> T? {
        attempt = Attempt(limit: limit, deadline: deadline)
        defer { attempt = nil }
        let result = work()
        return attempt?.missed == true ? nil : result
    }
    /// Asks one app quickly, then once more with patience. Nil if it still doesn't answer.
    static func ask<T>(_ work: () -> T) -> T? {
        attempt(limit: pickerMessagingTimeout, work)
            ?? attempt(limit: patientTimeout, until: patientDeadline, work)
    }
    /// When a second pass starting now has to end, however many apps it asks.
    static var patientDeadline: TimeInterval { ProcessInfo.processInfo.systemUptime + patientBudget }

    /// Known to the element itself; doesn't ask the app.
    private static func pid(of el: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        return AXUIElementGetPid(el, &pid) == .success ? pid : nil
    }
    static func element(_ el: AXUIElement, _ name: String) -> AXUIElement? { elementValue(el, name).0 }
    static func elementValue(_ el: AXUIElement, _ name: String) -> (AXUIElement?, AXError) {
        let (v, error) = value(el, name)
        guard let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return (nil, error) }
        return ((v as! AXUIElement), error)
    }
    static func string(_ el: AXUIElement, _ name: String) -> String? { copy(el, name) as? String }
    static func bool(_ el: AXUIElement, _ name: String) -> Bool { (copy(el, name) as? Bool) ?? false }
    static func elements(_ el: AXUIElement, _ name: String) -> [AXUIElement] {
        elementList(el, name).0
    }
    static func elementList(_ el: AXUIElement, _ name: String) -> ([AXUIElement], AXError) {
        let (value, error) = value(el, name)
        guard error == .success, let arr = value as? [AnyObject] else { return ([], error) }
        return (arr.compactMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }, error)
    }
    /// Pickers are interactive and ask every app, so each gets little time at first. Only the ones that miss it are
    /// asked again, with `patientTimeout` per read and `patientBudget` seconds for all of them together.
    static let pickerMessagingTimeout: Float = 0.1
    private static let patientBudget: TimeInterval = 1
    static let patientTimeout: Float = 0.5
    /// How long any other request waits for an app. The system's own limit is several seconds, all of it on the main
    /// thread, so one hung app froze every bar. Busy apps take up to ~175 ms (Catalyst, just after an unhide).
    static let messagingTimeout: Float = 1
    /// Watching an app or a window is asked for once, often while the app is still launching, and isn't retried.
    static let registrationTimeout: Float = 6

    /// Sets the limit for this process; elements with one of their own keep it.
    static func limitWaiting() { AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), messagingTimeout) }

    static func acceptsTab(_ window: AXUIElement, hidden: Bool) -> Bool {
        guard let frame = frame(window) else { return false }
        var resizable = DarwinBoolean(false)
        _ = read(window) { AXUIElementIsAttributeSettable(window, kAXSizeAttribute as CFString, &resizable) }
        return WindowTabs.accepts(role: string(window, kAXRoleAttribute), subrole: string(window, kAXSubroleAttribute),
                                  hidden: hidden, resizable: resizable.boolValue,
                                  hasMinimizeButton: element(window, kAXMinimizeButtonAttribute) != nil,
                                  size: frame.size)
    }

    /// A retained AppKit window can keep its server ID after close, but its AX element is invalid.
    static func isInvalidWindow(_ w: AXUIElement) -> Bool {
        var value: CFTypeRef?
        return read(w) { AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &value) } == .invalidUIElement
    }
    static func frame(_ w: AXUIElement) -> CGRect? { frameAndFullScreen(w)?.frame }
    /// In one request, as each is a round trip to the app. An attribute the app doesn't have comes back as an error value.
    static func frameAndFullScreen(_ w: AXUIElement) -> (frame: CGRect, fullScreen: Bool)? {
        var result: CFArray?
        let names = [kAXPositionAttribute, kAXSizeAttribute, "AXFullScreen"] as CFArray
        guard read(w, { AXUIElementCopyMultipleAttributeValues(w, names, AXCopyMultipleAttributeOptions(), &result) }) == .success,
              let values = result as? [AnyObject], values.count == 3,
              CFGetTypeID(values[0]) == AXValueGetTypeID(), CFGetTypeID(values[1]) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        guard AXValueGetValue(values[0] as! AXValue, .cgPoint, &pt), AXValueGetValue(values[1] as! AXValue, .cgSize, &sz) else { return nil }
        return (CGRect(origin: pt, size: sz), values[2] as? Bool ?? false)
    }
    static func setFrame(_ w: AXUIElement, _ r: CGRect) {
        guard isSelectedWindow(w) else { return }
        var pt = r.origin, sz = r.size
        guard let pv = AXValueCreate(.cgPoint, &pt), let sv = AXValueCreate(.cgSize, &sz) else { return }
        AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, sv)
        AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, pv)
        AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, sv)
    }
    /// Only the representative of an AppKit tab set can be on screen or in the app's
    /// AX window list. Check at mutations as a merge can run without an AX notification.
    static func isSelectedWindow(_ w: AXUIElement, pid knownPID: pid_t? = nil) -> Bool {
        guard let id = windowID(w) else { return false }
        if Screens.windowPresence([id])?[id] == true { return true }
        guard let pid = knownPID ?? pid(of: w) else { return false }
        let app = AXUIElementCreateApplication(pid)
        if primaryWindowAttributes.contains(where: { element(app, $0).flatMap(windowID) == id }) { return true }
        return elements(app, kAXWindowsAttribute).contains { windowID($0) == id }
    }
    static func raise(_ w: AXUIElement) {
        if isSelectedWindow(w) { AXUIElementPerformAction(w, kAXRaiseAction as CFString) }
    }
    static func setMinimized(_ w: AXUIElement, _ minimized: Bool) -> Bool {
        isSelectedWindow(w) &&
            AXUIElementSetAttributeValue(w, kAXMinimizedAttribute as CFString, minimized ? kCFBooleanTrue : kCFBooleanFalse) == .success
    }
    static func focus(_ w: AXUIElement, pid: pid_t, frontmost: Bool = true) {
        guard isSelectedWindow(w, pid: pid) else { return }
        if frontmost {
            AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        }
        AXUIElementSetAttributeValue(w, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(w, kAXRaiseAction as CFString)
    }
    /// Presses the window's close (red) button. Works on hidden apps' windows too.
    @discardableResult
    static func close(_ w: AXUIElement) -> Bool {
        guard isSelectedWindow(w), let b = element(w, kAXCloseButtonAttribute) else { return false }
        return AXUIElementPerformAction(b, kAXPressAction as CFString) == .success
    }
    static func windowID(_ w: AXUIElement) -> CGWindowID? {
        var id: CGWindowID = 0
        return read(w) { _AXUIElementGetWindow(w, &id) } == .success && id != 0 ? id : nil      // asks the app too
    }
}

// MARK: - Screen coordinates (AX uses a top-left origin; AppKit uses bottom-left)

enum Screens {
    static var primaryHeight: CGFloat { NSScreen.screens.first?.frame.height ?? 0 }
    static func flip(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }
    /// Usable area (below the menu bar, above the Dock) of the screen holding `r`, in AX coordinates.
    static func visibleAX(for r: CGRect) -> CGRect? {
        let cocoa = flip(r)
        func overlap(_ s: NSScreen) -> CGFloat { let i = s.frame.intersection(cocoa); return i.isNull ? 0 : i.width * i.height }
        guard let screen = NSScreen.screens.max(by: { overlap($0) < overlap($1) }) else { return nil }
        return flip(screen.visibleFrame)
    }
    /// Moves (and if needed shrinks) a window frame so its tabs fit next to it on its screen.
    static func roomForBar(_ r: CGRect, _ room: Room) -> CGRect {
        visibleAX(for: r).map { Geometry.fit(r, room: room, in: $0) } ?? r
    }
    /// Where a frame saved earlier goes on the screens there are now (see Geometry.restored).
    static func restored(_ r: CGRect, _ room: Room) -> CGRect {
        visibleAX(for: r).map { Geometry.restored(r, room: room, in: $0) } ?? r
    }
    /// Keeps a window clear of its tabs on its screen (see Geometry.clear).
    static func clampBelowBar(_ f: CGRect, previous: CGRect?, room: Room) -> CGRect {
        visibleAX(for: f).map { Geometry.clear(f, previous: previous, room: room, in: $0) } ?? f
    }
    /// The window's real on-screen frame, straight from the window server. Unlike the
    /// Accessibility position, this updates live while a window is being dragged.
    static func liveBounds(_ wid: CGWindowID) -> CGRect? {
        liveBounds([wid])[wid]
    }
    /// Several windows' live frames from one window-server call (for following drags every frame).
    static func liveBounds(_ wids: [CGWindowID]) -> [CGWindowID: CGRect] {
        guard !wids.isEmpty else { return [:] }
        guard let list = windowDescriptions(wids) else { return [:] }
        var out: [CGWindowID: CGRect] = [:]
        for w in list {
            guard let id = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value, let d = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: d) else { continue }
            out[id] = r
        }
        return out
    }
    /// All matching IDs, including hidden and off-Space windows, with their on-screen flags.
    /// Nil means the server did not answer. An absent key means the server no longer knows that ID.
    static func windowPresence(_ wids: [CGWindowID]) -> [CGWindowID: Bool]? {
        guard !wids.isEmpty else { return [:] }
        guard let list = windowDescriptions(wids) else { return nil }
        var presence: [CGWindowID: Bool] = [:]
        for w in list {
            guard let id = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value else { return nil }
            presence[id] = w[kCGWindowIsOnscreen as String] as? Bool ?? false
        }
        return presence
    }
    static func windowDescriptions(_ wids: [CGWindowID]) -> [[String: Any]]? {
        // A CFArray of the IDs themselves (no callbacks), as the window server wants.
        let raw: [UnsafeRawPointer?] = wids.map { UnsafeRawPointer(bitPattern: UInt($0)) }
        guard let ids = raw.withUnsafeBufferPointer({ CFArrayCreate(nil, UnsafeMutablePointer(mutating: $0.baseAddress), $0.count, nil) }),
              let list = CGWindowListCreateDescriptionFromArray(ids) as? [[String: Any]] else { return nil }
        return list
    }
    /// The on-screen window IDs, front to back (cheap; see _CGWindowListCreate).
    static func onScreenIDs() -> [CGWindowID] {
        let opts = CGWindowListOption([.optionOnScreenOnly, .excludeDesktopElements]).rawValue
        guard let a = _CGWindowListCreate(opts, 0)?.takeRetainedValue() else { return [] }
        return (0..<CFArrayGetCount(a)).map { CGWindowID(UInt(bitPattern: CFArrayGetValueAtIndex(a, $0))) }
    }
    /// From one window-server call: the normal-level windows on screen, front to back, with their frames
    /// (AX coordinates), and Huddle's own windows on screen (any level), front to back, with theirs.
    /// All the frames come from the same moment, so during a Space switch they all include the slide offset.
    static func windowStack() -> (stack: [(id: CGWindowID, pid: pid_t, frame: CGRect)], own: [(id: CGWindowID, frame: CGRect)]) {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return ([], []) }
        let me = ProcessInfo.processInfo.processIdentifier
        var stack: [(id: CGWindowID, pid: pid_t, frame: CGRect)] = [], own: [(id: CGWindowID, frame: CGRect)] = []
        for w in list {
            guard let id = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let d = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: d) else { continue }
            if pid == me { own.append((id, r)); continue }
            guard (w[kCGWindowLayer as String] as? Int) == 0 else { continue }
            stack.append((id, pid, r))
        }
        return (stack, own)
    }
}

// MARK: - App info

enum Apps {
    /// Running apps by bundle ID. Looking an app up used to walk every running app each time (about half of
    /// Huddle's CPU time, since every tab's state asks several times a second), so the map is kept and only
    /// rebuilt after the list of running apps changes (KVO on NSWorkspace, which includes an app quitting).
    private static var byBid: [String: NSRunningApplication] = [:]
    private static var stale = true
    private static let watcher = NSWorkspace.shared.observe(\.runningApplications) { _, _ in
        if Thread.isMainThread { stale = true } else { DispatchQueue.main.async { stale = true } }
    }
    static func running(_ bid: String?) -> NSRunningApplication? {
        guard let bid else { return nil }
        _ = watcher
        // No isTerminated check here: it asks LaunchServices every time. A quit app leaves the list, which
        // marks the map stale.
        if stale {
            var m: [String: NSRunningApplication] = [:]
            for a in NSWorkspace.shared.runningApplications where !a.isTerminated {
                if let b = a.bundleIdentifier, m[b] == nil { m[b] = a }
            }
            byBid = m
            names.removeAll()
            stale = false
        }
        return byBid[bid]
    }
    /// The version in the app's Info.plist as it is on disk now (`Bundle` would answer from its cache).
    static func version(_ app: NSRunningApplication) -> String? {
        guard let url = app.bundleURL?.appendingPathComponent("Contents/Info.plist"), let data = try? Data(contentsOf: url),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        let parts = ["CFBundleShortVersionString", "CFBundleVersion"].compactMap { info[$0] as? String }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
    static func url(_ bid: String) -> URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) }
    private static var fileNames: [String: String] = [:]
    /// Running apps' names. Asking an app for its name goes to LaunchServices every time, and every tab's state
    /// needs it, so they're kept as long as `byBid`.
    private static var names: [String: String] = [:]
    static func name(_ bid: String) -> String {
        let app = running(bid)       // first: it drops `names` if they're out of date
        if let n = names[bid] { return n }
        if let n = app?.localizedName { names[bid] = n; return n }
        if let n = fileNames[bid] { return n }
        guard let u = url(bid) else { return bid }
        let n = FileManager.default.displayName(atPath: u.path).replacingOccurrences(of: ".app", with: "")
        fileNames[bid] = n
        return n
    }
    static func icon(_ bid: String) -> NSImage? {
        let img = running(bid)?.icon ?? url(bid).map { NSWorkspace.shared.icon(forFile: $0.path) }
        return img.map(small)
    }
    static func small(_ img: NSImage) -> NSImage {
        let copy = img.copy() as! NSImage
        copy.size = NSSize(width: 16, height: 16)
        return copy
    }
    /// Regular (Dock) apps that are running, sorted by name.
    static func candidates() -> [NSRunningApplication] {
        let me = Bundle.main.bundleIdentifier
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && !$0.isTerminated }
            .filter { guard let b = $0.bundleIdentifier else { return false }; return b != me }
            .sorted { ($0.localizedName ?? "").localizedCaseInsensitiveCompare($1.localizedName ?? "") == .orderedAscending }
    }
}

// MARK: - Unread badges (read from the Dock)

enum DockBadges {
    private(set) static var current: [String: String] = [:]
    private static var items: [String: AXUIElement] = [:]     // Dock icon per bundle ID
    private static var scanned = Date.distantPast
    private static var dockPid: pid_t = 0

    /// Re-reads the red badge on the Dock icons of `bids` (the grouped apps). Returns true if anything
    /// changed. Finding the icons means walking the whole Dock, so that's only redone every 30 s, when
    /// the Dock restarts, or when an open app's icon is missing or gone (it just launched or quit).
    static func poll(_ bids: Set<String>) -> Bool {
        guard let dock = Apps.running("com.apple.dock") else { return false }
        let missing = bids.contains { items[$0] == nil && Apps.running($0) != nil }
        let age = Date().timeIntervalSince(scanned)
        if dock.processIdentifier != dockPid || age > 30 || (missing && age > 5) {
            dockPid = dock.processIdentifier
            scanned = Date()
            items = [:]
            for list in AX.elements(AXUIElementCreateApplication(dockPid), kAXChildrenAttribute) {
                for item in AX.elements(list, kAXChildrenAttribute) {
                    guard let url = AX.copy(item, "AXURL") as? URL, let bid = Bundle(url: url)?.bundleIdentifier else { continue }
                    items[bid] = item
                }
            }
        }
        var found: [String: String] = [:]
        for bid in bids {
            guard let item = items[bid] else { continue }
            var v: CFTypeRef?
            switch AXUIElementCopyAttributeValue(item, "AXStatusLabel" as CFString, &v) {
            case .success: if let s = v as? String { found[bid] = s }
            case .invalidUIElement: items[bid] = nil          // the icon went away; look again next time
            default: break                                    // no badge
            }
        }
        defer { current = found }
        return found != current
    }
}
