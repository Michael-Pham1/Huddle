import AppKit
import QuartzCore
import ApplicationServices
import Carbon.HIToolbox
import ServiceManagement
import UniformTypeIdentifiers

// MARK: - Split animations

/// Huddle can't animate other apps' windows (moving them frame by frame through Accessibility is jumpy,
/// and hiding is instant), so when a split starts, ends, comes back or swaps with another tab, it covers
/// the group's windows with cards (the app's icon on a window-coloured card) that slide and resize from
/// the old layout to the new one, while the real windows change underneath. Then the cards fade away.
/// A floating panel that's never re-levelled (see the glass level gotcha) and ignores the mouse.
final class SplitCurtain {
    static let shared = SplitCurtain()
    static let duration: TimeInterval = 0.4
    private let panel: NSPanel
    private var cards: [String: NSView] = [:]
    private var generation = 0
    private var animDone = false
    private var windowsReady = false
    private(set) var playing = false

    private init() {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle, .fullScreenAuxiliary]
        panel.contentView = NSView()
        panel.contentView?.wantsLayer = true
    }

    /// `before`/`after`: each app on screen and its window's frame (AX coordinates), before and after the
    /// change. Apps in both move and resize; leaving ones slide out toward their side and fade; arriving
    /// ones slide in from their side (or fade in, if they fill the frame).
    func play(before: [String: CGRect], after: [String: CGRect]) {
        stop()
        let all = Array(before.values) + Array(after.values)
        guard var union = all.first else { return }
        for r in all { union = union.union(r) }
        generation += 1
        playing = true
        animDone = false
        windowsReady = false
        let screen = Screens.flip(union)
        panel.setFrame(screen, display: false)
        panel.alphaValue = 1
        guard let root = panel.contentView else { return }
        root.subviews.forEach { $0.removeFromSuperview() }
        cards = [:]
        // AX → the panel's own coordinates (y up).
        func local(_ r: CGRect) -> NSRect {
            NSRect(x: r.minX - union.minX, y: union.maxY - r.maxY, width: r.width, height: r.height)
        }
        let mid = union.midX
        // Off to the side the window is on, by 40% of its width.
        func slid(_ r: CGRect) -> NSRect {
            let l = local(r)
            return l.offsetBy(dx: (r.midX < mid ? -1 : 1) * r.width * 0.4, dy: 0)
        }
        let fills = { (r: CGRect) in abs(r.width - union.width) < 2 }
        // A plain backdrop over the whole area for the whole animation, so the real windows (which change
        // right away underneath) only show once the cards have arrived and everything fades.
        let backdrop = NSView(frame: local(union))
        backdrop.wantsLayer = true
        NSApp.effectiveAppearance.performAsCurrentDrawingAppearance {
            backdrop.layer?.backgroundColor = NSColor.windowBackgroundColor.blended(withFraction: 0.18, of: .black)?.cgColor
        }
        backdrop.layer?.cornerRadius = 16
        root.addSubview(backdrop)
        var leaving: [(NSView, NSRect)] = [], moving: [(NSView, NSRect)] = [], arriving: [(NSView, NSRect)] = []
        // Leaving cards go underneath, arriving ones on top.
        for (bid, r) in before where after[bid] == nil {
            let c = Self.card(bid, frame: local(r))
            root.addSubview(c)
            leaving.append((c, fills(r) ? local(r) : slid(r)))
        }
        for (bid, r) in before where after[bid] != nil {
            let c = Self.card(bid, frame: local(r))
            root.addSubview(c)
            moving.append((c, local(after[bid]!)))
        }
        for (bid, r) in after where before[bid] == nil {
            let c = Self.card(bid, frame: fills(r) ? local(r).insetBy(dx: r.width * 0.02, dy: r.height * 0.02) : slid(r))
            c.alphaValue = 0
            root.addSubview(c)
            arriving.append((c, local(r)))
        }
        panel.orderFrontRegardless()
        // Draw the cover now, before the caller unhides any app: otherwise the apps can show for a frame
        // before the cards do.
        panel.display()
        CATransaction.flush()
        let gen = generation
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = Self.duration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            ctx.allowsImplicitAnimation = true
            for (c, to) in leaving { c.animator().frame = to; c.animator().alphaValue = 0 }
            for (c, to) in moving { c.animator().frame = to }
            for (c, to) in arriving { c.animator().frame = to; c.animator().alphaValue = 1 }
        }, completionHandler: { [weak self] in
            guard let self, self.generation == gen else { return }
            self.animDone = true
            self.finishIfReady(gen)
        })
        // If the windows never report ready, uncover them anyway.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self, self.generation == gen else { return }
            self.windowsReady = true
            self.finishIfReady(gen)
        }
    }

    /// The real windows are in place (the old tab is hidden): fade the cards once they've arrived.
    func windowsInPlace() {
        guard playing else { return }
        let gen = generation
        // A moment for the apps to draw at their new size.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, self.generation == gen else { return }
            self.windowsReady = true
            self.finishIfReady(gen)
        }
    }

    private func finishIfReady(_ gen: Int) {
        guard playing, generation == gen, animDone, windowsReady else { return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.12
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self, self.generation == gen else { return }
            self.stop()
        })
    }

    func stop() {
        generation += 1
        playing = false
        panel.orderOut(nil)
        panel.contentView?.subviews.forEach { $0.removeFromSuperview() }
        cards = [:]
    }

    private static func card(_ bid: String, frame: NSRect) -> NSView {
        let v = NSView(frame: frame)
        v.wantsLayer = true
        guard let l = v.layer else { return v }
        var bg = NSColor.windowBackgroundColor.cgColor, border = NSColor.separatorColor.cgColor
        NSApp.effectiveAppearance.performAsCurrentDrawingAppearance {
            bg = NSColor.windowBackgroundColor.cgColor
            border = NSColor.separatorColor.cgColor
        }
        l.backgroundColor = bg
        l.cornerRadius = 16
        l.borderWidth = 1
        l.borderColor = border
        l.masksToBounds = true
        let icon = NSImageView(image: Apps.icon(bid) ?? NSImage())
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = true
        icon.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin, .maxYMargin]
        icon.frame = NSRect(x: (frame.width - 72) / 2, y: (frame.height - 72) / 2, width: 72, height: 72)
        v.addSubview(icon)
        return v
    }
}
