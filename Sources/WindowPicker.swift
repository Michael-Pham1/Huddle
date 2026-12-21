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

    var currentApp: NSRunningApplication? {
        guard let app = Apps.running(bid), app.processIdentifier == pid, AX.windowID(window) == wid,
              AX.isSelectedWindow(window, pid: pid),
              AX.acceptsTab(window, hidden: app.isHidden) else { return nil }
        return app
    }

    static func focused(in app: NSRunningApplication) -> AXUIElement? {
        let element = AX.pickerApplication(app.processIdentifier)
        guard let window = AX.element(element, kAXFocusedWindowAttribute) else { return nil }
        AXUIElementSetMessagingTimeout(window, AX.pickerMessagingTimeout)
        return window
    }

    struct Section {
        let name: String
        let icon: NSImage?
        let windows: [WindowChoice]
    }

    /// A running Dock app with no window, which can be asked to open one.
    struct WindowlessApp {
        let bid: String
        let name: String
        let icon: NSImage?
    }

    /// Every open window by app, and the apps that have none, from one pass over the Dock apps.
    static func scan() -> (sections: [Section], windowless: [WindowlessApp]) {
        var seen = Set<CGWindowID>()
        var windowless: [WindowlessApp] = []
        // A visible app's windows on other Spaces can be missing from Accessibility, so the window server is
        // asked too: once at most, and only if some app seems to have none.
        lazy var openElsewhere = Spaces.appsWithOpenWindows()
        let sections: [Section] = Apps.candidates().compactMap { app in
            guard let bid = app.bundleIdentifier else { return nil }
            let element = AX.pickerApplication(app.processIdentifier)
            let hidden = app.isHidden
            let (elements, error) = windowElements(of: element)
            let windows: [WindowChoice] = elements.compactMap { w in
                AXUIElementSetMessagingTimeout(w, AX.pickerMessagingTimeout)
                guard let wid = AX.windowID(w), seen.insert(wid).inserted,
                      AX.acceptsTab(w, hidden: hidden) else { return nil }
                return WindowChoice(app: app, bid: bid, window: w, wid: wid)
            }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            let name = app.localizedName ?? bid, icon = app.icon.map(Apps.small)
            guard windows.isEmpty else { return Section(name: name, icon: icon, windows: windows) }
            if WindowTabs.canOpenWindow(answered: error == .success && primaryWindowsAnswered(element),
                                        hasWindow: elements.contains(where: isWindow),
                                        hasWaitingTab: Huddle.shared.tabs(of: bid).contains { $0.tab.window == nil },
                                        hasServerWindow: openElsewhere?.contains(app.processIdentifier) ?? true) {
                windowless.append(WindowlessApp(bid: bid, name: name, icon: icon))
            }
            return nil
        }
        return (sections, windowless)
    }

    /// The app's window list, then its focused and main windows (so some come twice): some Catalyst apps and
    /// apps on other Spaces expose only those. The error is the window list's.
    static func windowElements(of app: AXUIElement) -> ([AXUIElement], AXError) {
        let (listed, error) = AX.elementList(app, kAXWindowsAttribute)
        return (listed + AX.primaryWindowAttributes.reversed().compactMap { AX.element(app, $0) }, error)
    }

    /// Whether the app really said it has no main or focused window, rather than timing out.
    private static func primaryWindowsAnswered(_ app: AXUIElement) -> Bool {
        AX.primaryWindowAttributes.allSatisfy { name in
            var value: CFTypeRef?
            let error = AXUIElementCopyAttributeValue(app, name as CFString, &value)
            return error == .success || error == .noValue
        }
    }

    /// Finder lists the desktop, a scroll area, among its windows. An element that can't say counts as a window.
    private static func isWindow(_ element: AXUIElement) -> Bool {
        AX.string(element, kAXRoleAttribute) != kAXScrollAreaRole
    }
}
