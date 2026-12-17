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

    static func sections() -> [Section] {
        var seen = Set<CGWindowID>()
        return Apps.candidates().compactMap { app in
            guard let bid = app.bundleIdentifier else { return nil }
            let element = AX.pickerApplication(app.processIdentifier)
            let hidden = app.isHidden
            // Some Catalyst apps and apps on other Spaces expose only their focused or main window.
            var elements = AX.elements(element, kAXWindowsAttribute)
            for attr in AX.primaryWindowAttributes.reversed() {
                if let w = AX.element(element, attr) { elements.append(w) }
            }
            let windows: [WindowChoice] = elements.compactMap { w in
                AXUIElementSetMessagingTimeout(w, AX.pickerMessagingTimeout)
                guard let wid = AX.windowID(w), seen.insert(wid).inserted,
                      AX.acceptsTab(w, hidden: hidden) else { return nil }
                return WindowChoice(app: app, bid: bid, window: w, wid: wid)
            }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            guard !windows.isEmpty else { return nil }
            return Section(name: app.localizedName ?? bid, icon: app.icon.map(Apps.small), windows: windows)
        }
    }
}
