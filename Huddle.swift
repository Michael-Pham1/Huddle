// Huddle — group windows from different apps into one tabbed window.
//
// How it works: every group has one frame. The active tab's app window is moved into
// that frame and a tab bar is drawn on top of it; the group's other apps are hidden
// (like ⌘H). Hidden apps don't appear in Mission Control, so each group shows up as a
// single window there.

import AppKit
import QuartzCore
import ApplicationServices
import Carbon.HIToolbox
import ServiceManagement

@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

@_silgen_name("CGSMainConnectionID") func CGSMainConnectionID() -> Int32
@_silgen_name("CGSGetActiveSpace") func CGSGetActiveSpace(_ cid: Int32) -> UInt64
@_silgen_name("CGSCopySpacesForWindows") func CGSCopySpacesForWindows(_ cid: Int32, _ mask: Int32, _ wids: CFArray) -> CFArray?
@_silgen_name("CGSMoveWindowsToManagedSpace") func CGSMoveWindowsToManagedSpace(_ cid: Int32, _ wids: CFArray, _ space: UInt64)

let barHeight: CGFloat = 30
/// How far the bar extends down *behind* the app window, filling in its rounded top corners.
let cornerFill: CGFloat = 40

/// Spaces (virtual desktops). The bar is pinned to the same Space as its group's window
/// so it slides in and out with it when you switch Spaces.
enum Spaces {
    static let cid = CGSMainConnectionID()
    static var active: UInt64 { CGSGetActiveSpace(cid) }
    static func of(_ wid: Int) -> UInt64? {
        (CGSCopySpacesForWindows(cid, 0x7, [wid] as CFArray) as? [UInt64])?.first
    }
    static func move(_ wid: Int, to space: UInt64) { CGSMoveWindowsToManagedSpace(cid, [wid] as CFArray, space) }
}

// MARK: - Accessibility helpers

enum AX {
    static func copy(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
    }
    static func element(_ el: AXUIElement, _ name: String) -> AXUIElement? {
        guard let v = copy(el, name), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }
    static func string(_ el: AXUIElement, _ name: String) -> String? { copy(el, name) as? String }
    static func bool(_ el: AXUIElement, _ name: String) -> Bool { (copy(el, name) as? Bool) ?? false }

    static func windows(pid: pid_t) -> [AXUIElement] {
        guard let arr = copy(AXUIElementCreateApplication(pid), kAXWindowsAttribute) as? [AnyObject] else { return [] }
        return arr.compactMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
    }
    static func isUsable(_ w: AXUIElement) -> Bool {
        guard string(w, kAXRoleAttribute) == kAXWindowRole, !bool(w, kAXMinimizedAttribute) else { return false }
        let sub = string(w, kAXSubroleAttribute)
        return sub == nil || sub == kAXStandardWindowSubrole
    }
    static func mainWindow(pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        for name in [kAXMainWindowAttribute, kAXFocusedWindowAttribute] {
            if let w = element(app, name), isUsable(w) { return w }
        }
        return windows(pid: pid).first(where: isUsable)
    }
    static func frame(_ w: AXUIElement) -> CGRect? {
        guard let p = copy(w, kAXPositionAttribute), let s = copy(w, kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &pt), AXValueGetValue(s as! AXValue, .cgSize, &sz) else { return nil }
        return CGRect(origin: pt, size: sz)
    }
    static func setFrame(_ w: AXUIElement, _ r: CGRect) {
        var pt = r.origin, sz = r.size
        guard let pv = AXValueCreate(.cgPoint, &pt), let sv = AXValueCreate(.cgSize, &sz) else { return }
        AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, sv)
        AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, pv)
        AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, sv)
    }
    static func focus(_ w: AXUIElement, pid: pid_t) {
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(w, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(w, kAXRaiseAction as CFString)
    }
    static func windowID(_ w: AXUIElement) -> CGWindowID? {
        var id: CGWindowID = 0
        return _AXUIElementGetWindow(w, &id) == .success && id != 0 ? id : nil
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
    /// Moves a window frame down if needed so the tab bar fits above it on its screen.
    static func roomForBar(_ r: CGRect) -> CGRect {
        guard let visible = visibleAX(for: r) else { return r }
        var f = r
        let minTop = visible.minY + barHeight
        if f.minY < minTop { f.origin.y = minTop }
        if f.maxY > visible.maxY { f.size.height = max(200, visible.maxY - f.minY) }
        return f
    }
    /// Keeps a window's top edge below the tab bar. If its top edge was being dragged
    /// (height changed, bottom stayed put) the bottom is kept; otherwise the window shifts down.
    static func clampBelowBar(_ f: CGRect, previous: CGRect?) -> CGRect {
        guard let v = visibleAX(for: f) else { return f }
        let limit = v.minY + barHeight
        guard f.minY < limit - 0.5 else { return f }
        var r = f
        if let p = previous, abs(p.height - f.height) > 0.5, abs(p.maxY - f.maxY) < 1 {
            r.origin.y = limit
            r.size.height = max(100, f.maxY - limit)
        } else {
            r.origin.y = limit
            if r.maxY > v.maxY { r.size.height = max(200, v.maxY - limit) }
        }
        return r
    }

    /// The window's real on-screen frame, straight from the window server. Unlike the
    /// Accessibility position, this updates live while a window is being dragged.
    static func liveBounds(_ wid: CGWindowID) -> CGRect? {
        guard let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], wid) as? [[String: Any]])?.first,
              let dict = info[kCGWindowBounds as String] as? NSDictionary,
              let r = CGRect(dictionaryRepresentation: dict as CFDictionary) else { return nil }
        return r
    }

    /// Window IDs on the current Space, front to back.
    static func windowOrder() -> [CGWindowID] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        return list.compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value }
    }
}

// MARK: - App info

enum Apps {
    static func running(_ bid: String?) -> NSRunningApplication? {
        guard let bid else { return nil }
        return NSRunningApplication.runningApplications(withBundleIdentifier: bid).first { !$0.isTerminated }
    }
    static func url(_ bid: String) -> URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) }
    static func name(_ bid: String) -> String {
        if let n = running(bid)?.localizedName { return n }
        if let u = url(bid) { return FileManager.default.displayName(atPath: u.path).replacingOccurrences(of: ".app", with: "") }
        return bid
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
    static func candidates(excluding: Set<String>) -> [NSRunningApplication] {
        let me = Bundle.main.bundleIdentifier
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && !$0.isTerminated }
            .filter { guard let b = $0.bundleIdentifier else { return false }; return b != me && !excluding.contains(b) }
            .sorted { ($0.localizedName ?? "").localizedCaseInsensitiveCompare($1.localizedName ?? "") == .orderedAscending }
    }
}

// MARK: - Menu item with a closure

final class ActionItem: NSMenuItem {
    private let handler: () -> Void
    init(_ title: String, image: NSImage? = nil, state: NSControl.StateValue = .off, _ handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
        self.image = image
        self.state = state
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func fire() { handler() }
}

func disabledItem(_ title: String) -> NSMenuItem {
    let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
    i.isEnabled = false
    return i
}

func submenuItem(_ title: String, _ menu: NSMenu) -> NSMenuItem {
    let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
    i.submenu = menu
    return i
}

// MARK: - Tab view

final class TabView: NSView {
    var onClick: (() -> Void)?
    var onClose: (() -> Void)? { didSet { needsLayout = true } }
    var menuProvider: (() -> NSMenu)?
    private let active: Bool
    private var hovering = false { didSet { if hovering != oldValue { needsDisplay = true } } }
    private var overClose = false { didSet { if overClose != oldValue { needsDisplay = true } } }
    private var closeRect: NSRect { NSRect(x: bounds.width - 22, y: (bounds.height - 16) / 2, width: 16, height: 16) }
    private static let xmark = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Remove from group")?
        .withSymbolConfiguration(.init(pointSize: 8, weight: .bold))
    private let label = NSTextField(labelWithString: "")
    private let iconView = NSImageView()
    private let hasIcon: Bool

    /// Width that fits the whole title (used for the group-name label).
    var fittingWidth: CGFloat { label.intrinsicContentSize.width + 20 }

    init(title: String, icon: NSImage?, active: Bool, dimmed: Bool, tooltip: String? = nil, isName: Bool = false) {
        self.active = active
        hasIcon = icon != nil
        super.init(frame: .zero)
        toolTip = tooltip
        if let icon {
            iconView.image = icon
            iconView.alphaValue = dimmed ? 0.45 : 1
            addSubview(iconView)
        }
        label.stringValue = title
        label.font = hasIcon ? .systemFont(ofSize: 12, weight: active ? .semibold : .regular)
            : isName ? .systemFont(ofSize: 12, weight: .bold) : .systemFont(ofSize: 16, weight: .light)
        label.lineBreakMode = .byTruncatingTail
        label.textColor = dimmed ? .tertiaryLabelColor : (active ? .labelColor : .secondaryLabelColor)
        label.alignment = hasIcon ? .left : .center
        addSubview(label)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self))
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let h = bounds.height
        let lh = label.intrinsicContentSize.height
        if hasIcon {
            iconView.frame = NSRect(x: 8, y: (h - 16) / 2, width: 16, height: 16)
            let reserve: CGFloat = onClose == nil ? 36 : 54   // leave room for the × button
            label.frame = NSRect(x: 29, y: (h - lh) / 2, width: max(0, bounds.width - reserve), height: lh)
        } else {
            label.frame = NSRect(x: 0, y: (h - lh) / 2, width: bounds.width, height: lh)
        }
    }
    override func draw(_ dirtyRect: NSRect) {
        if active || hovering {
            NSColor.labelColor.withAlphaComponent(active ? 0.13 : 0.06).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }
        // × button, shown while hovering the tab.
        if hovering, onClose != nil, let x = TabView.xmark {
            if overClose {
                NSColor.labelColor.withAlphaComponent(0.15).setFill()
                NSBezierPath(ovalIn: closeRect).fill()
            }
            let color: NSColor = overClose ? .labelColor : .secondaryLabelColor
            let img = x.withSymbolConfiguration(.init(paletteColors: [color])) ?? x
            let s = img.size
            img.draw(in: NSRect(x: closeRect.midX - s.width / 2, y: closeRect.midY - s.height / 2, width: s.width, height: s.height))
        }
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    private func isOverClose(_ event: NSEvent) -> Bool {
        onClose != nil && closeRect.insetBy(dx: -3, dy: -3).contains(convert(event.locationInWindow, from: nil))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true; overClose = isOverClose(event) }
    override func mouseMoved(with event: NSEvent) { hovering = true; overClose = isOverClose(event) }
    override func mouseExited(with event: NSEvent) { hovering = false; overClose = false }
    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { rightMouseDown(with: event) }
        else if isOverClose(event) { onClose?() }
        else { onClick?() }
    }
    override func rightMouseDown(with event: NSEvent) {
        if let m = menuProvider?() { NSMenu.popUpContextMenu(m, with: event, for: self) }
    }
}

// MARK: - Tab bar (a floating strip that sits on top of the group's window)

final class TabBar: NSPanel {
    var needsOrder = true
    var isAnimatingIn: Bool { alphaValue > 0 && alphaValue < 1 }
    private var signature = ""
    private let effect = NSVisualEffectView()

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 400, height: barHeight + cornerFill),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = true
        acceptsMouseMovedEvents = true
        // .transient keeps the bar out of Mission Control. Its Space is set explicitly (see Spaces).
        collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        effect.material = .titlebar
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.maskImage = TabBar.topRoundedMask(radius: 10)
        contentView = effect
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    static func topRoundedMask(radius: CGFloat) -> NSImage {
        let side = radius * 2 + 1
        let img = NSImage(size: NSSize(width: side, height: side), flipped: false) { r in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius).fill()
            NSRect(x: 0, y: 0, width: r.width, height: radius).fill()
            return true
        }
        img.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        img.resizingMode = .stretch
        return img
    }

    private var nameView: TabView?

    func update(_ g: TabGroup) {
        let sig = (g.title ?? "") + "#" + g.members.enumerated()
            .map { "\($0.element)|\($0.offset == g.active)|\(Apps.running($0.element) != nil)" }
            .joined(separator: ",")
        guard sig != signature else { return }
        signature = sig
        effect.subviews.forEach { $0.removeFromSuperview() }
        nameView = nil
        if let title = g.title {
            let n = TabView(title: title, icon: nil, active: false, dimmed: false, tooltip: "Click to rename this group", isName: true)
            n.onClick = { [weak g] in if let g { Huddle.shared.rename(g) } }
            n.menuProvider = { [weak g] in g.map { Huddle.shared.tabMenu($0, $0.active) } ?? NSMenu() }
            effect.addSubview(n)
            nameView = n
        }
        for (i, bid) in g.members.enumerated() {
            let running = Apps.running(bid) != nil
            let t = TabView(title: Apps.name(bid), icon: Apps.icon(bid), active: i == g.active, dimmed: !running,
                            tooltip: running ? nil : "\(Apps.name(bid)) isn't open. Click to open it.")
            t.onClick = { [weak g] in if let g { Huddle.shared.switchTo(g, i, activate: true) } }
            t.onClose = { [weak g] in if let g { Huddle.shared.remove(bid, from: g) } }
            t.menuProvider = { [weak g] in g.map { Huddle.shared.tabMenu($0, i) } ?? NSMenu() }
            effect.addSubview(t)
        }
        let plus = TabView(title: "+", icon: nil, active: false, dimmed: false, tooltip: "Add an app to this group")
        plus.onClick = { [weak g, weak plus] in
            guard let g, let plus else { return }
            Huddle.shared.addMenu(g).popUp(positioning: nil, at: NSPoint(x: 0, y: 0), in: plus)
        }
        effect.addSubview(plus)
        layoutTabs()
    }

    private func layoutTabs() {
        // Tabs live in the top strip; the bottom `cornerFill` points sit behind the app window.
        let y = effect.bounds.height - barHeight + 3
        let plusW: CGFloat = 28, gap: CGFloat = 2, pad: CGFloat = 5
        var x = pad
        if let nameView {
            let w = min(180, nameView.fittingWidth)
            nameView.frame = NSRect(x: x, y: y, width: w, height: barHeight - 6)
            x += w + 8
        }
        let views = effect.subviews.filter { $0 !== nameView }
        guard views.count > 1 else { return }
        let n = CGFloat(views.count - 1)
        let tabW = min(220, max(44, (effect.bounds.width - x - plusW - pad - gap * n) / n))
        for v in views.dropLast() {
            v.frame = NSRect(x: x, y: y, width: tabW, height: barHeight - 6)
            x += tabW + gap
        }
        views.last?.frame = NSRect(x: x, y: y, width: plusW, height: barHeight - 6)
    }

    /// Positions the bar on top of `windowFrame` (AX coordinates), extending down behind it.
    /// Returns true if there was no room above and the tabs had to overlap the window's top edge.
    @discardableResult
    func position(above windowFrame: CGRect) -> Bool {
        var top = windowFrame.minY - barHeight
        if let visible = Screens.visibleAX(for: windowFrame) { top = max(top, visible.minY) }
        let overlapping = top > windowFrame.minY - barHeight
        // The corner-fill strip only makes sense when the bar sits behind the window.
        let ax = CGRect(x: windowFrame.minX, y: top, width: windowFrame.width,
                        height: barHeight + (overlapping ? 0 : cornerFill))
        let r = Screens.flip(ax)
        if frame.size != r.size {
            setFrame(r, display: true)
            layoutTabs()
        } else if frame.origin != r.origin {
            setFrameOrigin(r.origin)
        }
        return overlapping
    }
    func hide() {
        if isVisible { orderOut(nil) }
        needsOrder = true
    }
    func invalidate() { signature = "" }
}

// MARK: - Group model

final class TabGroup {
    let id: UUID
    var members: [String]          // bundle identifiers, in tab order
    var active: Int
    var frame: CGRect?             // AX coordinates of the shared window frame
    var title: String?             // your name for the group (nil = list the apps)
    var windows: [String: AXUIElement] = [:]
    var lastFrameFix = Date.distantPast
    var observer: AXObserver?
    var observedWindow: AXUIElement?
    var activeWID: CGWindowID?
    var dragging = false          // bar is hidden while the window is dragged/resized
    var dragStart: CGRect?        // window frame when the mouse went down
    let bar = TabBar()

    func stopObserving() {
        if let o = observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(o), .commonModes) }
        observer = nil
        observedWindow = nil
    }

    init(id: UUID = UUID(), members: [String], active: Int = 0, frame: CGRect? = nil) {
        self.id = id
        self.members = members
        self.active = active
        self.frame = frame
    }
    var activeBundle: String? { members.indices.contains(active) ? members[active] : nil }
    var name: String { title ?? members.map(Apps.name).joined(separator: " + ") }
}

struct SavedGroup: Codable {
    var title: String?
    var id: UUID
    var members: [String]
    var active: Int
    var frame: CGRect?
}

// MARK: - Controller

final class Huddle: NSObject, NSMenuDelegate {
    static let shared = Huddle()

    private(set) var groups: [TabGroup] = []
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let me = Bundle.main.bundleIdentifier ?? ""
    private var suppressUntil = Date.distantPast
    private var switchTarget: String?
    private var trusted = false
    private var tick = 0
    private var fastTick = 0
    private var displayLink: CADisplayLink?
    @objc private func displayTick() { timerTick() }
    private var lastSaved: Data?
    private var hotKeys: [EventHotKeyRef?] = []

    func start() {
        statusItem.button?.image = NSImage(systemSymbolName: "rectangle.stack", accessibilityDescription: "Huddle")
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(self, selector: #selector(appActivated(_:)), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        nc.addObserver(self, selector: #selector(appTerminated(_:)), name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        nc.addObserver(self, selector: #selector(spaceChanged), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        nc.addObserver(self, selector: #selector(refreshAll), name: NSWorkspace.didHideApplicationNotification, object: nil)
        nc.addObserver(self, selector: #selector(refreshAll), name: NSWorkspace.didUnhideApplicationNotification, object: nil)

        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        trusted = AXIsProcessTrustedWithOptions(opts)

        load()
        registerHotKeys()
        if let link = NSScreen.main?.displayLink(target: self, selector: #selector(displayTick)) {
            link.add(to: .main, forMode: .common)       // fires once per screen refresh
            displayLink = link
        } else {
            let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { _ in Huddle.shared.timerTick() }
            RunLoop.main.add(timer, forMode: .common)
        }
        if trusted { restoreGroups() }
    }

    func stop() {
        save()
        for g in groups { for bid in g.members { if let a = Apps.running(bid), a.isHidden { a.unhide() } } }
    }

    private func restoreGroups() {
        for g in groups where Apps.running(g.activeBundle) != nil { switchTo(g, g.active, activate: false) }
    }

    // MARK: Refresh loop

    private func timerTick() {
        // 60×/s: while a mouse button is held (dragging/resizing), keep the bar glued to the window.
        if trusted { trackDrags(mouseDown: NSEvent.pressedMouseButtons != 0) }
        // Everything else runs 20×/s.
        fastTick += 1
        guard fastTick % 3 == 0 else { return }
        tick += 1
        if tick % 20 == 0 {
            let was = trusted
            trusted = AXIsProcessTrusted()
            if trusted && !was { restoreGroups() }
        }
        updateHotKeys()
        guard trusted, !groups.isEmpty else { return }
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        // The group you're using updates 20×/s so the bar follows drags; others 3×/s.
        let busy = groups.filter { tick % 6 == 0 || $0.activeBundle == front || front == me }
        guard !busy.isEmpty else { return }
        let order = Screens.windowOrder()
        for g in busy { refresh(g, order: order) }
        if tick % 40 == 0 { save() }
    }

    @objc func refreshAll() {
        guard trusted else { return }
        let order = Screens.windowOrder()
        for g in groups { refresh(g, order: order) }
    }

    @objc private func spaceChanged() {
        refreshAll()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { self.refreshAll() }
    }

    private func window(_ g: TabGroup, _ bid: String, pid: pid_t) -> AXUIElement? {
        if let w = g.windows[bid], AX.isUsable(w), AX.frame(w) != nil { return w }
        let w = AX.mainWindow(pid: pid)
        g.windows[bid] = w
        return w
    }

    // MARK: Live window tracking

    /// Subscribes to move/resize notifications for the group's active window.
    private func observe(_ g: TabGroup, _ w: AXUIElement, pid: pid_t) {
        if let o = g.observedWindow, CFEqual(o, w) { return }
        g.stopObserving()
        var obs: AXObserver?
        let created = AXObserverCreate(pid, { _, _, _, refcon in
            guard let refcon else { return }
            Huddle.shared.windowChanged(Unmanaged<TabGroup>.fromOpaque(refcon).takeUnretainedValue())
        }, &obs)
        guard created == .success, let obs else { return }
        let ref = Unmanaged.passUnretained(g).toOpaque()
        AXObserverAddNotification(obs, w, kAXMovedNotification as CFString, ref)
        AXObserverAddNotification(obs, w, kAXResizedNotification as CFString, ref)
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
        g.observer = obs
        g.observedWindow = w
    }

    /// Called the instant the active window moves or resizes.
    func windowChanged(_ g: TabGroup) {
        guard groups.contains(where: { $0 === g }), Date() > suppressUntil,
              let w = g.observedWindow, var f = AX.frame(w) else { return }
        // Don't let the window's top edge go into the tab bar's space.
        let clamped = Screens.clampBelowBar(f, previous: g.frame)
        if clamped != f {
            AX.setFrame(w, clamped)
            f = AX.frame(w) ?? clamped
        }
        g.frame = f
        if g.bar.isVisible {
            let live = clamped == f ? g.activeWID.flatMap(Screens.liveBounds) : nil
            g.bar.position(above: live ?? f)
        }
    }

    /// A separate window can't stay perfectly glued to another app's window mid-drag, so instead
    /// the bar disappears as soon as the window starts moving/resizing and fades back in, in its
    /// new spot, when you let go.
    private var mouseWasDown = false
    private func trackDrags(mouseDown: Bool) {
        defer { mouseWasDown = mouseDown }
        if mouseDown {
            let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            for g in groups where g.activeBundle == front {
                guard let wid = g.activeWID, let live = Screens.liveBounds(wid) else { continue }
                if !mouseWasDown { g.dragStart = live; continue }        // mouse just went down
                if !g.dragging, let start = g.dragStart, live != start {  // window started moving
                    g.dragging = true
                    g.bar.alphaValue = 0
                }
            }
        } else if mouseWasDown {
            for g in groups {
                g.dragStart = nil
                guard g.dragging else { continue }
                g.dragging = false
                if let wid = g.activeWID, let live = Screens.liveBounds(wid) { g.bar.position(above: live) }
                windowChanged(g)        // apply the "stay below the tabs" rule to the final frame
                refreshAll()
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.15
                    g.bar.animator().alphaValue = 1
                }
            }
        }
    }

    private func refresh(_ g: TabGroup, order: [CGWindowID]) {
        let settled = Date() > suppressUntil
        // Self-heal: if the "active" tab is hidden/closed but another app in the group is showing,
        // treat the showing one as active so its bar appears.
        if settled, Apps.running(g.activeBundle)?.isHidden ?? true,
           let visible = g.members.firstIndex(where: { $0 != g.activeBundle && Apps.running($0)?.isHidden == false }) {
            g.active = visible
        }
        g.bar.update(g)
        guard let bid = g.activeBundle, let app = Apps.running(bid), !app.isHidden,
              let w = window(g, bid, pid: app.processIdentifier), var f = AX.frame(w),
              let wid = AX.windowID(w), !AX.bool(w, "AXFullScreen"), let space = Spaces.of(Int(wid))
        else { g.bar.hide(); return }
        observe(g, w, pid: app.processIdentifier)
        g.activeWID = wid
        if settled {
            // Fallback for apps that don't send move/resize notifications: fix it up after the
            // mouse is released (at most once a second).
            let fixed = Screens.clampBelowBar(f, previous: g.frame)
            if fixed != f, NSEvent.pressedMouseButtons == 0, Date().timeIntervalSince(g.lastFrameFix) > 1 {
                g.lastFrameFix = Date()
                AX.setFrame(w, fixed)
                f = AX.frame(w) ?? f
            }
            // Follow the window when you move or resize it.
            if f != g.frame { g.frame = f }
        }
        let bar = g.bar
        // Position from the live on-screen frame (the Accessibility frame lags during drags).
        let overlapping = bar.position(above: Screens.liveBounds(wid) ?? f)
        if !bar.isVisible {
            bar.alphaValue = 0          // order in invisibly, then move to the right Space
            bar.orderFrontRegardless()
            bar.needsOrder = true
        }
        if Spaces.of(bar.windowNumber) != space {
            Spaces.move(bar.windowNumber, to: space)
            bar.needsOrder = true
        }
        // Keep the bar stacked directly *below* the app window, so the window covers the
        // corner-fill strip except at its rounded corners. (If the tabs had to overlap the
        // window because there's no room above it, stack it directly above instead.)
        if space == Spaces.active {
            let barID = CGWindowID(bar.windowNumber)
            let wi = order.firstIndex(of: wid), bi = order.firstIndex(of: barID)
            let inPlace = wi != nil && bi != nil && bi! == wi! + (overlapping ? -1 : 1)
            if bar.needsOrder || !inPlace {
                bar.order(overlapping ? .above : .below, relativeTo: Int(wid))
                bar.needsOrder = false
            }
        }
        if !g.dragging && bar.alphaValue < 1 && !bar.isAnimatingIn { bar.alphaValue = 1 }
    }

    // MARK: Switching tabs

    func switchTo(_ g: TabGroup, _ index: Int, activate: Bool) {
        guard g.members.indices.contains(index) else { return }
        let previous = g.active
        g.active = index
        let bid = g.members[index]
        suppressUntil = Date().addingTimeInterval(0.5)
        switchTarget = bid
        guard let app = Apps.running(bid) else {
            // Not open yet: launch it. When it activates, appActivated() places it.
            if let url = Apps.url(bid) {
                let cfg = NSWorkspace.OpenConfiguration()
                cfg.activates = true
                NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, _ in }
            }
            refreshAll()
            return
        }
        if app.isHidden { app.unhide() }
        place(g, app, previous: previous, attempts: 15, activate: activate)
        save()
    }

    private func place(_ g: TabGroup, _ app: NSRunningApplication, previous: Int, attempts: Int, activate: Bool) {
        guard let bid = app.bundleIdentifier, g.activeBundle == bid else { return }
        let pid = app.processIdentifier
        if let w = AX.mainWindow(pid: pid) {
            g.windows[bid] = w
            if g.frame == nil, let f = AX.frame(w) { g.frame = Screens.roomForBar(f) }
            if let f = g.frame, AX.frame(w) != f { AX.setFrame(w, f) }
            if activate { app.activate(); AX.focus(w, pid: pid) }
            hideOthers(g, except: bid, focus: activate ? app : nil)
        } else if attempts > 0 {
            if attempts == 15 {
                // Running but no window (e.g. you closed it): "reopen" it like clicking its Dock icon.
                if let url = app.bundleURL {
                    let cfg = NSWorkspace.OpenConfiguration()
                    cfg.activates = activate
                    NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, _ in }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                self.place(g, app, previous: previous, attempts: attempts - 1, activate: activate)
            }
        } else if previous != g.active, g.members.indices.contains(previous) {
            g.active = previous   // the app never showed a window; stay on the old tab
            refreshAll()
        }
    }

    private func hideOthers(_ g: TabGroup, except bid: String, focus app: NSRunningApplication?) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            for other in g.members where other != bid {
                if let a = Apps.running(other), !a.isHidden { a.hide() }
            }
            if let app, !app.isActive {
                app.activate()
                AXUIElementSetAttributeValue(AXUIElementCreateApplication(app.processIdentifier),
                                             kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            }
            self.refreshAll()
        }
    }

    func cycle(_ step: Int) {
        guard let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
              let g = group(containing: front), g.members.count > 1 else { return }
        let n = g.members.count
        switchTo(g, ((g.active + step) % n + n) % n, activate: true)
    }

    // MARK: App events

    @objc private func appActivated(_ n: Notification) {
        guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bid = app.bundleIdentifier, bid != me else { return }
        if let g = group(containing: bid), let i = g.members.firstIndex(of: bid) {
            let switching = Date() < suppressUntil
            if switching, let t = switchTarget, t != bid, g.members.contains(t) {
                // Side effect of hiding the old tab; ignore.
            } else if i != g.active {
                // ⌘Tab / Dock click on another app in the group → switch to its tab.
                switchTo(g, i, activate: false)
            } else if !switching {
                // Active tab came forward (e.g. just launched or reopened): make sure it's in place.
                let othersVisible = g.members.contains { $0 != bid && Apps.running($0)?.isHidden == false }
                let w = AX.mainWindow(pid: app.processIdentifier)
                if othersVisible || w == nil || (g.frame != nil && w.flatMap(AX.frame) != g.frame) {
                    place(g, app, previous: i, attempts: 15, activate: false)
                }
            }
        }
        updateHotKeys()
        refreshAll()
    }

    @objc private func appTerminated(_ n: Notification) {
        guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bid = app.bundleIdentifier else { return }
        for g in groups where g.members.contains(bid) {
            g.windows[bid] = nil
            g.bar.invalidate()
            if g.activeBundle == bid,
               let next = g.members.indices.first(where: { g.members[$0] != bid && Apps.running(g.members[$0]) != nil }) {
                switchTo(g, next, activate: false)
            }
        }
        refreshAll()
    }

    // MARK: Group editing

    func group(containing bid: String) -> TabGroup? { groups.first { $0.members.contains(bid) } }

    func createGroup(anchor: NSRunningApplication, with other: NSRunningApplication) {
        guard let a = anchor.bundleIdentifier, let b = other.bundleIdentifier, a != b else { return }
        if let g = group(containing: a) { add(b, to: g); return }
        detach(b)
        let g = TabGroup(members: [a, b])
        if let w = AX.mainWindow(pid: anchor.processIdentifier), let f = AX.frame(w) {
            g.frame = Screens.roomForBar(f)
            AX.setFrame(w, g.frame!)
        }
        groups.append(g)
        switchTo(g, 1, activate: true)
        save()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak g] in
            if let g, Huddle.shared.groups.contains(where: { $0 === g }) { Huddle.shared.rename(g, isNew: true) }
        }
    }

    func add(_ bid: String, to g: TabGroup) {
        guard !g.members.contains(bid) else { return }
        detach(bid)
        g.members.append(bid)
        switchTo(g, g.members.count - 1, activate: true)
        save()
    }

    private func detach(_ bid: String) {
        if let g = group(containing: bid) { remove(bid, from: g) }
    }

    func remove(_ bid: String, from g: TabGroup) {
        guard let i = g.members.firstIndex(of: bid) else { return }
        let wasActive = i == g.active
        g.members.remove(at: i)
        g.windows[bid] = nil
        if let a = Apps.running(bid), a.isHidden { a.unhide() }
        if g.members.count < 2 { dissolve(g); return }
        if i < g.active { g.active -= 1 }
        g.active = min(g.active, g.members.count - 1)
        if wasActive { switchTo(g, g.active, activate: true) }
        refreshAll()
        save()
    }

    func dissolve(_ g: TabGroup) {
        for bid in g.members { if let a = Apps.running(bid), a.isHidden { a.unhide() } }
        g.bar.hide()
        g.stopObserving()
        groups.removeAll { $0 === g }
        save()
    }

    // MARK: Menus

    func addMenu(_ g: TabGroup) -> NSMenu {
        let m = NSMenu()
        let apps = Apps.candidates(excluding: Set(g.members))
        if apps.isEmpty { m.addItem(disabledItem("No other apps are open")) }
        for a in apps {
            guard let b = a.bundleIdentifier else { continue }
            var title = a.localizedName ?? b
            if let other = group(containing: b) { title += "  (moves from \(other.name))" }
            m.addItem(ActionItem(title, image: a.icon.map(Apps.small)) { [weak g] in
                if let g { Huddle.shared.add(b, to: g) }
            })
        }
        return m
    }

    /// Asks for a group name. An empty name goes back to listing the apps.
    func rename(_ g: TabGroup, isNew: Bool = false) {
        let alert = NSAlert()
        alert.messageText = isNew ? "Name your new group" : "Rename group"
        alert.informativeText = g.members.map(Apps.name).joined(separator: ", ")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = g.title ?? ""
        field.placeholderString = "e.g. Messaging"
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: isNew ? "Skip" : "Cancel")
        alert.window.initialFirstResponder = field
        NSApp.activate()
        let saved = alert.runModal() == .alertFirstButtonReturn
        if saved {
            let t = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            g.title = t.isEmpty ? nil : t
            g.bar.invalidate()
            save()
        }
        // Hand focus back to the group's app.
        if let app = Apps.running(g.activeBundle) {
            app.activate()
            AXUIElementSetAttributeValue(AXUIElementCreateApplication(app.processIdentifier),
                                         kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        }
        refreshAll()
    }

    func tabMenu(_ g: TabGroup, _ i: Int) -> NSMenu {
        let m = NSMenu()
        guard g.members.indices.contains(i) else { return m }
        let bid = g.members[i]
        m.addItem(ActionItem(g.title == nil ? "Name This Group…" : "Rename “\(g.name)”…") { [weak g] in
            if let g { Huddle.shared.rename(g) }
        })
        m.addItem(.separator())
        m.addItem(ActionItem("Remove \(Apps.name(bid)) from Group") { [weak g] in if let g { Huddle.shared.remove(bid, from: g) } })
        m.addItem(ActionItem("Ungroup All") { [weak g] in if let g { Huddle.shared.dissolve(g) } })
        m.addItem(.separator())
        m.addItem(submenuItem("Add App", addMenu(g)))
        return m
    }

    private func groupMenu(_ g: TabGroup) -> NSMenu {
        let m = NSMenu()
        for (i, bid) in g.members.enumerated() {
            m.addItem(ActionItem(Apps.name(bid), image: Apps.icon(bid), state: i == g.active ? .on : .off) { [weak g] in
                if let g { Huddle.shared.switchTo(g, i, activate: true) }
            })
        }
        m.addItem(.separator())
        m.addItem(submenuItem("Add App", addMenu(g)))
        let remove = NSMenu()
        for bid in g.members {
            remove.addItem(ActionItem(Apps.name(bid), image: Apps.icon(bid)) { [weak g] in if let g { Huddle.shared.remove(bid, from: g) } })
        }
        m.addItem(submenuItem("Remove App", remove))
        m.addItem(ActionItem(g.title == nil ? "Name Group…" : "Rename…") { [weak g] in if let g { Huddle.shared.rename(g) } })
        m.addItem(ActionItem("Ungroup") { [weak g] in if let g { Huddle.shared.dissolve(g) } })
        return m
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        trusted = AXIsProcessTrusted()
        if !trusted {
            menu.addItem(ActionItem("⚠︎ Grant Accessibility Access…") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
            })
            menu.addItem(.separator())
        }

        // The app you were using before clicking the menu bar icon.
        if let front = NSWorkspace.shared.frontmostApplication, let fb = front.bundleIdentifier,
           fb != me, front.activationPolicy == .regular {
            if let fg = group(containing: fb) {
                menu.addItem(submenuItem("Add App to \(fg.name)", addMenu(fg)))
            } else {
                let sub = NSMenu()
                let apps = Apps.candidates(excluding: [fb])
                if apps.isEmpty { sub.addItem(disabledItem("No other apps are open")) }
                for a in apps {
                    var title = a.localizedName ?? "?"
                    if let b = a.bundleIdentifier, let other = group(containing: b) { title += "  (adds \(front.localizedName ?? fb) to \(other.name))" }
                    sub.addItem(ActionItem(title, image: a.icon.map(Apps.small)) {
                        if let b = a.bundleIdentifier, let other = Huddle.shared.group(containing: b) {
                            Huddle.shared.add(fb, to: other)
                        } else {
                            Huddle.shared.createGroup(anchor: front, with: a)
                        }
                    })
                }
                menu.addItem(submenuItem("Group \(front.localizedName ?? fb) With", sub))
            }
        } else {
            menu.addItem(disabledItem("Click an app's window, then open this menu to group it"))
        }

        if !groups.isEmpty {
            menu.addItem(.separator())
            menu.addItem(disabledItem("Groups"))
            for g in groups {
                let item = submenuItem(g.name, groupMenu(g))
                item.image = Apps.icon(g.activeBundle ?? "")
                if g.title != nil { item.toolTip = g.members.map(Apps.name).joined(separator: ", ") }
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())
        menu.addItem(disabledItem("Previous / next tab:  ⌘J  /  ⌘K  (in grouped apps)"))
        let enabled = SMAppService.mainApp.status == .enabled
        menu.addItem(ActionItem("Open at Login", state: enabled ? .on : .off) {
            do {
                if enabled { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() }
            } catch { NSLog("Huddle: login item change failed: \(error)") }
        })
        menu.addItem(ActionItem("Quit Huddle") { NSApp.terminate(nil) })
    }

    // MARK: Hotkeys (⌘J previous tab, ⌘K next tab)
    // Only registered while a grouped app is frontmost, so ⌘J/⌘K keep working normally everywhere else.

    private func registerHotKeys() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            let step = hk.id == 1 ? -1 : 1   // ⌘J = previous (left), ⌘K = next (right)
            DispatchQueue.main.async { Huddle.shared.cycle(step) }
            return noErr
        }, 1, &spec, nil, nil)
    }

    private func updateHotKeys() {
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let want = trusted && front.map { group(containing: $0) != nil } == true
        guard want != !hotKeys.isEmpty else { return }
        if want {
            for (id, key) in [(UInt32(1), kVK_ANSI_J), (UInt32(2), kVK_ANSI_K)] {
                var ref: EventHotKeyRef?
                RegisterEventHotKey(UInt32(key), UInt32(cmdKey), EventHotKeyID(signature: OSType(0x4855444C), id: id),
                                    GetApplicationEventTarget(), 0, &ref)
                hotKeys.append(ref)
            }
        } else {
            hotKeys.forEach { if let r = $0 { UnregisterEventHotKey(r) } }
            hotKeys.removeAll()
        }
    }

    // MARK: Persistence

    func save() {
        let saved = groups.map { SavedGroup(title: $0.title, id: $0.id, members: $0.members, active: $0.active, frame: $0.frame) }
        guard let data = try? JSONEncoder().encode(saved), data != lastSaved else { return }
        UserDefaults.standard.set(data, forKey: "groups")
        lastSaved = data
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: "groups"),
              let saved = try? JSONDecoder().decode([SavedGroup].self, from: data) else { return }
        lastSaved = data
        groups = saved.filter { $0.members.count >= 2 }.map {
            let g = TabGroup(id: $0.id, members: $0.members, active: min(max(0, $0.active), $0.members.count - 1), frame: $0.frame)
            g.title = $0.title
            return g
        }
    }
}

// MARK: - App entry

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) { Huddle.shared.start() }
    func applicationWillTerminate(_ notification: Notification) { Huddle.shared.stop() }
}

@main
enum Main {
    static let delegate = AppDelegate()
    static func main() {
        let app = NSApplication.shared
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
