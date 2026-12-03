import Foundation

/// How often the app reads its tabs for the helper, takes the Dock badge's count and asks the
/// shown sidebars for their diff counts: each second while one of its windows can be seen, less
/// often while the app is hidden or every window is covered or in the Dock. A job's start or exit
/// has no notification, so the read never stops; a tab opened, closed or retitled is sent at once
/// whatever the cadence, and the app shown again reads at once.
public enum ReportCadence {
    /// A job's change shows in a visible sidebar within this, plus the timer's tolerance.
    public static let shown: TimeInterval = 1
    /// Nobody sees a row change now; the helper still learns of an agent that exited, and the Dock
    /// badge still moves, a few seconds late.
    public static let unseen: TimeInterval = 5

    public static func interval(appHidden: Bool, anyWindowShown: Bool) -> TimeInterval {
        !appHidden && anyWindowShown ? shown : unseen
    }

    /// The timer's tolerance: room for macOS to fire it with other wakeups.
    public static func tolerance(for interval: TimeInterval) -> TimeInterval { interval / 2 }
}
