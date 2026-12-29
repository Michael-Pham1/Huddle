import AppKit
import ApplicationServices

/// An open window offered by a picker or drag. The PID and window number guard against stale actions.
struct WindowChoice {
    let bid: String
    let pid: pid_t
    let wid: CGWindowID
    let window: AXUIElement
    let title: String

    init(app: NSRunningApplication, bid: String, window: AXUIElement, wid: CGWindowID) {
        self.bid = bid
        pid = app.processIdentifier
        self.wid = wid
        self.window = window
        let raw = AX.string(window, kAXTitleAttribute)
        let name = app.localizedName ?? bid
        let actual = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
        title = TabRestore.cleanTitle(raw, app: name) ?? actual.flatMap { $0.isEmpty ? nil : $0 } ?? "Untitled Window"
    }

    enum Unusable: Error { case notResponding, gone }

    /// The app, if the window can still be used. Asked on a click or drop, so it waits as long as any other request.
    func currentApp() -> Result<NSRunningApplication, Unusable> {
        guard let app = Apps.running(bid), app.processIdentifier == pid else { return .failure(.gone) }
        AXUIElementSetMessagingTimeout(window, 0)       // a dragged window has a shorter limit (see `focused`)
        guard let usable = AX.attempt(limit: AX.messagingTimeout, {
            AX.windowID(window) == wid && AX.isSelectedWindow(window, pid: pid) && AX.acceptsTab(window, hidden: app.isHidden)
        }) else { return .failure(.notResponding) }
        return usable ? .success(app) : .failure(.gone)
    }

    /// The window a drag may be moving. Its element keeps the short limit, as it's read again while the mouse is down.
    static func focused(in app: NSRunningApplication) -> AXUIElement? {
        guard let window = AX.attempt(limit: AX.pickerMessagingTimeout, { focusedWindow(of: app) }) ?? nil else { return nil }
        AXUIElementSetMessagingTimeout(window, AX.pickerMessagingTimeout)
        return window
    }

    static func focusedWindow(of app: NSRunningApplication) -> AXUIElement? {
        AX.element(AXUIElementCreateApplication(app.processIdentifier), kAXFocusedWindowAttribute)
    }

    struct Section {
        let name: String
        let icon: NSImage?
        let windows: [WindowChoice]
    }

    /// A running Dock app with no window to list: one that can be asked to open one, or that isn't responding.
    struct ListedApp {
        let bid: String
        let name: String
        let icon: NSImage?
    }

    struct Scan {
        var sections: [Section] = []
        var windowless: [ListedApp] = []
        var unresponsive: [ListedApp] = []
    }

    /// Every open window by app, the apps that have none, and the apps that didn't answer. Slow apps get a second,
    /// more patient pass once the others are done, so only they cost anything extra.
    static func scan() -> Scan {
        // A visible app's windows on other Spaces can be missing from Accessibility, so the window server is
        // asked too: once at most, and only if some app seems to have none.
        lazy var openElsewhere = Spaces.appsWithOpenWindows()
        let apps = Apps.candidates()
        var found = apps.map { app in AX.attempt(limit: AX.pickerMessagingTimeout) { Contents(of: app) } }
        if found.contains(where: { $0 == nil }) {
            let deadline = AX.patientDeadline
            for i in apps.indices where found[i] == nil {
                found[i] = AX.attempt(limit: AX.patientTimeout, until: deadline) { Contents(of: apps[i]) }
            }
        }
        var scan = Scan()
        for (app, contents) in zip(apps, found) {
            guard let bid = app.bundleIdentifier, contents != nil || !app.isTerminated else { continue }
            let listed = ListedApp(bid: bid, name: app.localizedName ?? bid, icon: app.icon.map(Apps.small))
            guard let contents else {
                scan.unresponsive.append(listed)
                continue
            }
            if !contents.windows.isEmpty {
                scan.sections.append(Section(name: listed.name, icon: listed.icon, windows: contents.windows))
            } else if WindowTabs.canOpenWindow(answered: contents.complete, hasWindow: contents.hasWindow,
                                               hasWaitingTab: Huddle.shared.tabs(of: bid).contains { $0.tab.window == nil },
                                               hasServerWindow: openElsewhere?.contains(app.processIdentifier) ?? true) {
                scan.windowless.append(listed)
            }
        }
        return scan
    }

    /// What one app says about its windows. Read inside `AX.attempt`, which discards it if any read timed out.
    private struct Contents {
        let windows: [WindowChoice]
        let complete: Bool
        let hasWindow: Bool

        init(of app: NSRunningApplication) {
            let (elements, complete) = windowElements(of: app)
            var seen = Set<CGWindowID>()
            let hidden = app.isHidden
            windows = elements.compactMap { w in
                guard let bid = app.bundleIdentifier, let wid = AX.windowID(w), seen.insert(wid).inserted,
                      AX.acceptsTab(w, hidden: hidden) else { return nil }
                return WindowChoice(app: app, bid: bid, window: w, wid: wid)
            }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            self.complete = complete
            hasWindow = !windows.isEmpty || elements.contains(where: isWindow)
        }
    }

    /// The app's window list, then its focused and main windows (so some come twice): some Catalyst apps and
    /// apps on other Spaces expose only those. Complete if the app gave its list, and gave its main and focused
    /// windows or said it has none.
    static func windowElements(of app: NSRunningApplication) -> (elements: [AXUIElement], complete: Bool) {
        let element = AXUIElementCreateApplication(app.processIdentifier)
        var (elements, error) = AX.elementList(element, kAXWindowsAttribute)
        var complete = error == .success
        for name in AX.primaryWindowAttributes.reversed() {
            let (window, error) = AX.elementValue(element, name)
            if let window { elements.append(window) }
            if error != .success && error != .noValue { complete = false }
        }
        return (elements, complete)
    }

    /// Finder lists the desktop, a scroll area, among its windows. An element that can't say counts as a window.
    private static func isWindow(_ element: AXUIElement) -> Bool {
        AX.string(element, kAXRoleAttribute) != kAXScrollAreaRole
    }
}
