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
    /// A sidebar waits docked for a pair to finish showing at most this long.
    static let holdDockLimit: TimeInterval = 2
    /// The new tab's window gets this long to come up before the group's other apps hide.
    static let hideOthersDelay: TimeInterval = 0.03
    /// Between tries to put a just-unhidden app's window in place (`place` tries 15 times).
    static let placeRetry: TimeInterval = 0.1
    /// While `place` retries, `handleMissingWindow` leaves the group alone this long.
    static let placingGrace: TimeInterval = 0.6
    /// A close or quit parked until the switch away from its tab runs anyway after this long.
    static let coveredFallback: TimeInterval = 2
    /// After the × button closes a window, the tab dims once the app has caught up.
    static let dimAfterClose: TimeInterval = 0.4

    // Opening an app that isn't open (or has no window)
    /// How often `waitForWindow` looks for the new window.
    static let openPoll: TimeInterval = 0.15
    /// Ask again (with activation) when nothing appeared after this long: a running app, or one still launching.
    static let openRetryRunning: TimeInterval = 1.5
    static let openRetryLaunching: TimeInterval = 4
    /// Give up opening after this long; the tab stays dim.
    static let openGiveUp: TimeInterval = 20
    /// An app this young may not have its first window yet.
    static let launchGrace: TimeInterval = 10
    /// A member that opened in the background is tucked into the group after this, then retried this often.
    static let tuckInDelay: TimeInterval = 1
    static let tuckInRetry: TimeInterval = 0.25

    // Windows
    /// Back from another app to a split: after raising the other side, the focused side is activated again.
    static let raisePartnerDelay: TimeInterval = 0.05
    /// After a window's destroyed or minimized notification, the app gets this long to finish closing it.
    static let windowGoneDelay: TimeInterval = 0.05
    /// The active tab's app has had no window for this long: treat it as closed.
    static let windowlessGrace: TimeInterval = 0.6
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
    /// Hidden members' windows are resized to the group's frame again after a layout change.
    static let resyncHidden: TimeInterval = 0.5
    static let resyncHiddenAfterDrag: TimeInterval = 0.3
    static let resyncHiddenAfterCreate: TimeInterval = 0.8
    static let resyncHiddenAfterRestore: TimeInterval = 1

    // Auto-Hide
    /// The bar stays out this long after the pointer leaves the window's edge.
    static let revealLinger: TimeInterval = 0.6
    /// Dragging another app's window shows hidden bars as drop targets for this long.
    static let dropTargetReveal: TimeInterval = 0.4
}
