import ApplicationServices
import Foundation

/// One observer per running member app. The app registrations outlive switches between its tabs.
final class AppWatch {
    let bid: String
    let pid: pid_t
    let launchDate: Date?
    /// Read now: an updater can replace the app before it quits.
    let version: String?
    let application: AXUIElement
    private let observer: AXObserver
    private var tabs: [AXUIElement: Tab] = [:]
    private var moving: Set<AXUIElement> = []
    private(set) var observesShown = false
    var pendingWindows: Set<AXUIElement> = []
    var nativeTabs: [CGWindowID: NativeTabSet] = [:]
    var didStartRestore = false
    var restore: AppRestore?
    private var restoreTitles: Set<AXUIElement> = []
    private var freed: [AXUIElement: CGWindowID] = [:]

    private static let visibilityNotes = [kAXUIElementDestroyedNotification, kAXWindowMiniaturizedNotification,
                                          kAXWindowDeminiaturizedNotification]
    private static let windowNotes = visibilityNotes + [kAXTitleChangedNotification]
    private static let movementNotes = [kAXMovedNotification, kAXResizedNotification]

    init?(bid: String, pid: pid_t, launchDate: Date?, version: String?) {
        var result: AXObserver?
        let error = AXObserverCreate(pid, { _, element, note, context in
            guard let context else { return }
            let watch = Unmanaged<AppWatch>.fromOpaque(context).takeUnretainedValue()
            Huddle.shared.appWatch(watch, element: element, note: note as String)
        }, &result)
        guard error == .success, let result else { return nil }
        self.bid = bid
        self.pid = pid
        self.launchDate = launchDate
        self.version = version
        application = AXUIElementCreateApplication(pid)
        observer = result
        AXUIElementSetMessagingTimeout(application, AX.registrationTimeout)
        observesShown = AXObserverAddNotification(result, application, kAXApplicationShownNotification as CFString,
                                                   Unmanaged.passUnretained(self).toOpaque()) == .success
        add([kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification],
            to: application)
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }

    deinit {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }

    private func add(_ notes: [String], to element: AXUIElement) {
        let context = Unmanaged.passUnretained(self).toOpaque()
        AXUIElementSetMessagingTimeout(element, AX.registrationTimeout)
        for note in notes { AXObserverAddNotification(observer, element, note as CFString, context) }
        AXUIElementSetMessagingTimeout(element, 0)       // back to the process's limit
    }

    private func remove(_ notes: [String], from element: AXUIElement) {
        for note in notes { AXObserverRemoveNotification(observer, element, note as CFString) }
    }

    func observe(_ tab: Tab, window: AXUIElement) {
        guard tabs[window] == nil else { return }
        tabs[window] = tab
        if restoreTitles.remove(window) != nil {
            add(Self.visibilityNotes, to: window)
        } else {
            add(Self.windowNotes, to: window)
        }
    }

    func observeRestoreTitle(_ window: AXUIElement) {
        if restoreTitles.insert(window).inserted { add([kAXTitleChangedNotification], to: window) }
    }

    func forgetRestoreTitle(_ window: AXUIElement) {
        if restoreTitles.remove(window) != nil { remove([kAXTitleChangedNotification], from: window) }
    }

    func finishRestore() {
        restore?.deadline?.cancel()
        restore = nil
        for window in restoreTitles { remove([kAXTitleChangedNotification], from: window) }
        restoreTitles.removeAll()
    }

    @discardableResult
    func forget(_ tab: Tab) -> Bool {
        guard let window = tab.window, tabs[window] === tab else { return false }
        let wasMoving = moving.contains(window)
        tabs[window] = nil
        setMoving(false, window: window)
        remove(Self.windowNotes, from: window)
        return wasMoving
    }

    func tab(for window: AXUIElement) -> Tab? { tabs[window] }

    func observeFreed(_ wid: CGWindowID, window: AXUIElement) {
        freed[window] = wid
        add(Self.visibilityNotes, to: window)
    }

    func forgetFreed(_ window: AXUIElement) {
        guard freed.removeValue(forKey: window) != nil else { return }
        remove(Self.visibilityNotes, from: window)
    }

    func freedID(for window: AXUIElement) -> CGWindowID? { freed[window] }

    func setMoving(_ enabled: Bool, window: AXUIElement) {
        if enabled {
            if tabs[window] != nil, moving.insert(window).inserted { add(Self.movementNotes, to: window) }
        } else if moving.remove(window) != nil {
            remove(Self.movementNotes, from: window)
        }
    }
}
