import AppKit

/// The window server's own word that a tracked window left the screen or is gone. Accessibility says nothing when an
/// app keeps a closed window's object around (AppKit's default for windows with a controller), so those closes went
/// unnoticed until the next focus change or 5 s check. The server only reports the windows asked for, so this costs
/// nothing until one of them goes. Without these private calls, that check still finds closed windows.
enum WindowEvents {
    private typealias Callback = @convention(c) (UInt32, UnsafeMutableRawPointer?, Int, UnsafeMutableRawPointer?) -> Void
    private typealias Register = @convention(c) (Int32, Callback, UInt32, UnsafeMutableRawPointer?) -> Int32
    private typealias Request = @convention(c) (Int32, UnsafePointer<CGWindowID>, Int32) -> Int32

    private static let destroyed: UInt32 = 804, orderedOut: UInt32 = 816

    private static var watched: Set<CGWindowID> = []
    /// Windows reported since the last delivery, and whether each is destroyed. Hiding an app reports all of its windows
    /// at once, so they're handled together.
    private static var gone: [CGWindowID: Bool] = [:]

    /// Set up on first use. Nil if this macOS doesn't have the calls.
    private static let request: Request? = {
        guard let sky = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
              let register = dlsym(sky, "SLSRegisterConnectionNotifyProc"),
              let request = dlsym(sky, "SLSRequestNotificationsForWindows") else { return nil }
        let callback: Callback = { event, data, length, _ in
            guard let data, length >= MemoryLayout<CGWindowID>.size else { return }
            WindowEvents.report(data.loadUnaligned(as: CGWindowID.self), destroyed: event == WindowEvents.destroyed)
        }
        for event in [destroyed, orderedOut] {
            guard unsafeBitCast(register, to: Register.self)(Spaces.cid, callback, event, nil) == 0 else { return nil }
        }
        return unsafeBitCast(request, to: Request.self)
    }()

    /// Replaces the windows to hear about.
    static func watch(_ wids: Set<CGWindowID>) {
        guard wids != watched, let request else { return }
        watched = wids
        _ = request(Spaces.cid, Array(wids), Int32(wids.count))
    }

    private static func report(_ wid: CGWindowID, destroyed: Bool) {
        guard watched.contains(wid) else { return }
        if gone.isEmpty {
            DispatchQueue.main.async {
                let batch = gone
                gone = [:]
                Huddle.shared.windowsLeftScreen(batch)
            }
        }
        gone[wid] = destroyed || gone[wid] == true
    }
}
