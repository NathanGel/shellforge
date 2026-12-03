import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Which process on the other end of the helper socket this app may hand a secret: an agent's
/// environment from the Keychain (`agents.armLaunch`) or the login environment a tunnel starts with
/// (`tunnels.start`).
///
/// The socket is a path any process of the user can listen on first, and the supervisor adopts what
/// it finds serving it. So the connection's own peer, as the kernel gives it (`LOCAL_PEERPID`), must
/// be a helper this app launched itself: a pid `DaemonSupervisor` started and has not yet seen end,
/// which is still this process's child. A child is not reaped, so its pid is not handed to another
/// process, until its parent hears it end, which is when it is forgotten here. A file or token
/// would prove nothing more: any process of the same user could read it. Code signatures would not
/// either, as the helper runs under the user's own Python.
///
/// A helper adopted from elsewhere, or one run by hand, still gets the app's sessions and answers
/// its requests: only what carries a secret is refused, with the error log and the sidebar saying so.
public enum HelperTrust {
    private static let launched = Locked<Set<pid_t>>([])

    /// `DaemonSupervisor` started `pid`.
    static func started(_ pid: pid_t) {
        guard pid > 0 else { return }
        _ = launched.withLock { $0.insert(pid) }
    }

    /// `pid` has ended: its number may now be any process's.
    static func ended(_ pid: pid_t) {
        _ = launched.withLock { $0.remove(pid) }
    }

    /// Whether `pid` is a helper this app launched, still running as its child.
    @Sendable public static func isLaunchedHelper(_ pid: pid_t) -> Bool {
        guard pid > 0, launched.withLock({ $0.contains(pid) }) else { return false }
        return parent(of: pid) == getpid()
    }

    static func parent(of pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return pid_t(info.pbi_ppid)
    }
}
