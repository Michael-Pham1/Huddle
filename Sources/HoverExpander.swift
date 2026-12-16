import AppKit
import QuartzCore

// MARK: - Hover to expand

/// An icons-only sidebar grows over its window to `sidebarExpanded` once the pointer has rested on it for
/// `delay`, and shrinks back once the pointer has been off it for `leaveDelay`.
///
///     idle ──pointer rests on the strip──▶ waiting ──`delay`, still there──▶ opening ──done──▶ open
///      ▲                                    │ pointer leaves, or a click                ▲          │ pointer off
///      └────────────────────────────────────┘                                  back on ┴─ closing ◀┘
///     closing ──done──▶ idle.   `collapse()` goes straight to idle from any phase.
///
/// The expander only keeps time and the width; the bar answers its questions (`canStart`, `pointerOnStrip`…)
/// and lays itself out again in `onWidth`.
final class HoverExpander: NSObject {
    enum Phase { case idle, waiting, opening, open, closing }

    static let delay: TimeInterval = 0.75         // the owner's pick, against accidental expansion
    static let leaveDelay: CFTimeInterval = 0.15
    static let duration: CFTimeInterval = 0.18

    private(set) var phase = Phase.idle
    /// The width it shows at while out (opening, open or closing).
    private(set) var width: CGFloat = 0
    /// Laid out wide: from the first frame out to the last frame back in.
    var isOut: Bool { phase == .opening || phase == .open || phase == .closing }

    // The bar's side.
    /// The sidebar's own width, which it shrinks back to.
    var baseWidth: () -> CGFloat = { 0 }
    /// Whether it may start (an icons-only sidebar that's showing, not mid-drag, …).
    var canStart: () -> Bool = { false }
    var pointerOnStrip: () -> Bool = { false }
    var pointerOnGlass: () -> Bool = { false }
    /// Mid-click, dragging a tab, renaming, or a menu open: stay out even with the pointer away.
    var busy: () -> Bool = { false }
    /// Something took the sidebar away (a window drag, hidden…): collapse at once.
    var mustCollapse: () -> Bool = { false }
    /// Lay out again for `width`, or as the plain strip once it's idle.
    var onWidth: () -> Void = {}
    /// The tab buttons show at once while fully open (and go first as it closes).
    var onPinButtons: (Bool) -> Void = { _ in }
    var onOpen: () -> Void = {}

    private weak var view: NSView?
    private var wait: DispatchWorkItem?
    private var link: CADisplayLink?
    private var from: CGFloat = 0
    private var target: CGFloat = 0
    private var start: CFTimeInterval = 0
    private var outsideSince: CFTimeInterval?

    /// `view` drives the display link (it has to be on screen).
    init(view: NSView) { self.view = view }

    /// The pointer came onto the strip, or a click on the bar ended.
    func pointerArrived() {
        switch phase {
        case .idle:
            guard canStart() else { return }
            phase = .waiting
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.phase == .waiting else { return }
                self.wait = nil
                self.phase = .idle
                if self.canStart(), self.pointerOnStrip() { self.open() }
            }
            wait = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.delay, execute: work)
        case .closing:
            move(to: sidebarExpanded, phase: .opening)    // back over it while it closes
        case .waiting, .opening, .open:
            break
        }
    }

    /// The pointer left the strip, or a click began on it: the wait starts over next time.
    func cancelWait() {
        guard phase == .waiting else { return }
        wait?.cancel()
        wait = nil
        phase = .idle
    }

    /// Back to the plain strip, at once.
    func collapse() {
        wait?.cancel()
        wait = nil
        link?.invalidate()
        link = nil
        onPinButtons(false)
        let wasOut = isOut
        phase = .idle
        width = 0
        if wasOut { onWidth() }
    }

    private func open() {
        width = baseWidth()
        outsideSince = nil
        phase = .opening
        onOpen()
        onWidth()
        move(to: sidebarExpanded, phase: .opening)
    }

    private func move(to w: CGFloat, phase p: Phase) {
        if p == .closing { onPinButtons(false) }
        phase = p
        from = width
        target = w
        start = CACurrentMediaTime()
        if link == nil, let view {
            let l = view.displayLink(target: self, selector: #selector(tick))
            l.add(to: .main, forMode: .common)
            link = l
        }
    }

    @objc private func tick() {
        guard isOut, !mustCollapse() else { collapse(); return }
        let now = CACurrentMediaTime()
        if pointerOnGlass() || busy() {
            outsideSince = nil
        } else if phase != .closing {
            if outsideSince == nil { outsideSince = now }
            if now - outsideSince! >= Self.leaveDelay { move(to: baseWidth(), phase: .closing) }
        }
        let t = min(1, (now - start) / Self.duration)
        let e = 1 - pow(1 - t, 3)                    // ease out
        let w = (from + (target - from) * e).rounded()
        if w != width { width = w; onWidth() }
        guard t >= 1 else { return }
        if phase == .closing {
            collapse()
        } else if phase == .opening {
            phase = .open
            onPinButtons(true)
        }
    }
}
