import AppKit

// MARK: - Split notice ("X and Y don't fit side by side")

/// The short notice next to a tab that couldn't split (owner: a shake plus this, no beep). One small,
/// mouse-transparent panel, made on first use: it fades in, holds for `Timing.splitNoticeHold`, fades out
/// and is ordered out, so nothing of it runs at rest. A click anywhere, or the pointer moving onto the bar,
/// ends it early; the event monitors for that exist only while it shows.
enum SplitNotice {
    private static var panel: NSPanel?
    private static let label = NSTextField(labelWithString: "")
    private static var monitors: [Any] = []
    /// Counts notices, so the hold or fade of an earlier one can't end a newer one.
    private static var generation = 0
    private static weak var bar: TabBar?
    /// The pointer was on the bar as the notice came up (it usually is: you just clicked a tab). Only
    /// moving onto the bar from elsewhere ends the notice.
    private static var pointerOnBar = false

    static func show(_ text: String, anchor: NSRect, window: NSRect?, placement: TabPlacement, bar b: TabBar) {
        let p = panel ?? make()
        label.stringValue = text
        let ls = label.intrinsicContentSize
        let w = min(ceil(ls.width), 420)            // long window titles truncate
        // Room to spare: text on glass draws a little wider than it measures. Centred, so it doesn't show.
        let size = NSSize(width: w + 34, height: 28)
        let screen = (NSScreen.screens.first { $0.frame.intersects(anchor) } ?? NSScreen.main)?.visibleFrame ?? anchor
        p.setFrame(Geometry.noticeFrame(anchor: anchor, size: size, placement: placement, window: window, screen: screen), display: false)
        let content = NSView(frame: NSRect(origin: .zero, size: size))
        label.frame = NSRect(x: 8, y: ((size.height - ls.height) / 2).rounded(), width: size.width - 16, height: ls.height)
        content.addSubview(label)
        p.contentView = TabBar.makeBackground(content, radius: size.height / 2)   // glass or the bar's color, as now
        p.appearance = b.appearance
        if !p.isVisible { p.alphaValue = 0 }
        p.orderFrontRegardless()
        // The shadow follows the window's shape as last drawn (empty at first, or the previous text's width):
        // draw the capsule now and redo the shadow, or its outline shows square corners.
        p.display()
        p.invalidateShadow()
        if let space = b.space, Spaces.of(p.windowNumber) != space { Spaces.move(p.windowNumber, to: space) }
        generation += 1
        let n = generation
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = Timing.splitNoticeFade
            p.animator().alphaValue = 1
        }
        bar = b
        pointerOnBar = b.tabsScreenRect.contains(NSEvent.mouseLocation)
        if monitors.isEmpty {
            let events: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .mouseMoved]
            if let m = NSEvent.addGlobalMonitorForEvents(matching: events, handler: { handle($0) }) { monitors.append(m) }
            if let m = NSEvent.addLocalMonitorForEvents(matching: events, handler: { handle($0); return $0 }) { monitors.append(m) }
        }
        after(Timing.splitNoticeFade + Timing.splitNoticeHold) { if n == generation { dismiss() } }
    }

    private static func handle(_ e: NSEvent) {
        if e.type == .mouseMoved {
            let on = bar?.tabsScreenRect.contains(NSEvent.mouseLocation) ?? false
            defer { pointerOnBar = on }
            guard on && !pointerOnBar else { return }
        }
        DispatchQueue.main.async { dismiss() }      // not from inside the monitor being removed
    }

    /// Fades the notice out and orders it out.
    static func dismiss() {
        guard let p = panel, !monitors.isEmpty else { return }
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        generation += 1
        let n = generation
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = Timing.splitNoticeFade
            p.animator().alphaValue = 0
        }, completionHandler: {
            if n == generation { p.orderOut(nil); p.contentView = nil }
        })
    }

    private static func make() -> NSPanel {
        let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        p.level = .floating          // with the bars, and ordered in after them, so it's above them
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.ignoresMouseEvents = true
        // Like the bars: out of Mission Control, and put on the bar's Space explicitly.
        p.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingTail
        label.alignment = .center
        panel = p
        return p
    }
}
