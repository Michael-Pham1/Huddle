import Foundation

// MARK: - Timing

/// Runs `work` on the main queue after `seconds`.
func after(_ seconds: TimeInterval, _ work: @escaping () -> Void) {
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
}

/// Every delay and grace period the controller waits on, in seconds, with why. Other apps answer
/// Accessibility calls and draw their windows on their own schedule, so these were tuned by watching
/// real apps (see AGENTS.md); change them with care.
enum Timing {
    // Switching tabs
    /// After a tab switch starts, `refresh` doesn't second-guess which tab is showing for this long.
    static let switchSettle: TimeInterval = 0.5
    /// The same, for focusing the other side of a showing split (nothing gets unhidden).
    static let focusSettle: TimeInterval = 0.3
    /// Auto-Hide: the bar shows this long after a switch, so you see it happen.
    static let switchFlash: TimeInterval = 1.2
    /// The new tab's window gets this long to come up before the group's other apps hide.
    static let hideOthersDelay: TimeInterval = 0.03
    /// A close or quit parked until the switch away from its tab runs anyway after this long.
    static let coveredFallback: TimeInterval = 2
    /// A switch waits for its window's un-minimize notification (the Genie animation takes 1–2 s); this is
    /// the backstop in case the app never sends it.
    static let restoreFallback: TimeInterval = 3
    /// A shown tab's window or app gone this soon after the app lost the front was closed or quit while in
    /// front (see `frontLost`). Not a wait: only compared against.
    static let frontLostRecently: TimeInterval = 1

    // Apps that quit and come back
    /// An app back within this long of quitting gets its tabs back (owner's call: about 2 minutes). Only compared
    /// against, when it returns.
    static let quitReturn: TimeInterval = 120
    /// Many apps close their windows just before they quit (Orca: 0.3 s). Windows closed this soon before count as
    /// open when it quit.
    static let closedBeforeQuit: TimeInterval = 2

    // Opening an app that isn't open (or has no window)
    /// Ask again (with activation) when nothing appeared after this long: a running app, or one still launching.
    static let openRetryRunning: TimeInterval = 1.5
    static let openRetryLaunching: TimeInterval = 4
    /// Give up opening after this long; the tab stays dim, or goes if it was added for a new window.
    static let openGiveUp: TimeInterval = 20
    /// Unlocked time to let an app restore its windows and settle their titles.
    static let launchGrace: TimeInterval = 10

    /// Tabs closing within this long of each other, and of Huddle being quit for a logout or restart, are taken for
    /// apps macOS quit for it. macOS gives an app about this long to quit before it calls the logout off.
    static let sessionEndRun: TimeInterval = 60

    // Windows
    /// Back from another app to a split: after raising the other side, the focused side is activated again.
    static let raisePartnerDelay: TimeInterval = 0.05
    /// Electron focus can precede creation by 18 ms, while a new window is still being set up.
    static let newWindowSettle: TimeInterval = 0.05
    /// Move/resize notifications for a split's sides are gathered this long before refitting the pair.
    static let reconcileDebounce: TimeInterval = 0.12
    /// After a drag of a split's side, AX gets this long to catch up before the pair is refitted.
    static let reconcileAfterDrag: TimeInterval = 0.1
    /// After a drag, the bar follows the window server's frame (AX can lag) for this long.
    static let liveFrameAfterDrag: TimeInterval = 0.5
    /// Fallback fixes to a window's frame (for apps that send no notifications) at most this often.
    static let frameFixInterval: TimeInterval = 1
    /// After a Space switch, refresh again once the slide has ended.
    static let spaceSettle: TimeInterval = 0.35
    /// Hidden and stacked windows are resized to the group's frame again after a layout change.
    static let resyncHidden: TimeInterval = 0.5
    static let resyncHiddenAfterDrag: TimeInterval = 0.3
    static let resyncHiddenAfterRestore: TimeInterval = 1

    // Auto-Hide
    /// The bar stays out this long after the pointer leaves the window's edge.
    static let revealLinger: TimeInterval = 0.6
    /// Dragging another app's window shows hidden bars as drop targets for this long.
    static let dropTargetReveal: TimeInterval = 0.4

    // Split view
    /// The "don't fit side by side" notice stays up this long after it appears (owner: about 2.5 s), then fades.
    static let splitNoticeHold: TimeInterval = 2.5
    static let splitNoticeFade: TimeInterval = 0.15
}
