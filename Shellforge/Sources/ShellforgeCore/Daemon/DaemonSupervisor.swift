// Ported from AiTerm (app/Sources/AiTermCore/Daemon/DaemonSupervisor.swift), GPLv3, Laurens D'Hondt.
import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Its work runs on `queue` (`start`/`stop` hop onto it, and the termination handler and timed
/// actions run on it), which keeps launches, exits and probes in order; what that work changes is
/// in `state`, so the compiler, not that convention, keeps every access under its lock.
public final class DaemonSupervisor: Sendable {
    /// `.running` is a spawned child; `.listening` is that child once its socket accepts
    /// connections, which is when the app connects. `.adopted` means a daemon we did not start is
    /// serving the socket, so there is no child process of ours to supervise — the app connects to
    /// it exactly as it would to `.listening`.
    public enum State: Equatable, Sendable {
        case stopped, starting, running(pid: Int32), listening(pid: Int32), adopted, failed(attempt: Int, message: String)
    }

    /// Mirrors `EXIT_ALREADY_RUNNING` in `Shellforge/daemon/shellforged/__main__.py`: the daemon's way of saying
    /// "another instance already owns this socket", which is a reason to adopt that instance, not
    /// to restart. Any other non-zero status is a genuine crash.
    public static let alreadyRunningExitStatus: Int32 = 3

    /// How long a child has to open its socket before it counts as a failed launch. A daemon binds
    /// about a tenth of a second after the spawn, and under half a second on the first launch after
    /// a build; it compiles every module from source each time (`PYTHONDONTWRITEBYTECODE`), so a
    /// cold disk or a loaded machine can stretch that several times over. Fifteen seconds is far
    /// past any of those, and is as long as the app waits for any answer from the helper.
    public static let bindDeadline: TimeInterval = 15

    private let python: URL, daemonDir: URL, supportDirectory: URL, socketPath: String, hookPort: Int, arguments: [String]?
    private let logURL: URL
    private let adoptedProbeInterval: TimeInterval
    /// Finds the helper already serving the socket before it is adopted (`RunningHelper.probe`).
    private let findRunning: @Sendable (_ socketPath: String) -> RunningHelper?
    private let replaceGrace: TimeInterval
    private let bindDeadline: TimeInterval
    private let stopGrace: TimeInterval
    private let backoff: @Sendable (_ attempt: Int) -> TimeInterval
    /// Where a failure goes in the error log: `ErrorLogging`, or a test's own list.
    private let recordError: @Sendable (_ message: String) -> Void
    private let onStateChange: @Sendable (State) -> Void
    private struct Supervision {
        var process: RunningChild?
        /// Children given up on for never listening that have not exited yet; `stop()` ends them.
        var abandoned: [RunningChild] = []
        var attempt = 0
        var stopping = false
        var startedAt = Date.distantPast
        /// Names the one timed action still to run — a probe for a new child's socket, a backoff
        /// restart or an adopted-daemon liveness probe. Scheduling another, an exit and `stop()`
        /// each bump it, which cancels the one outstanding.
        var scheduled = 0
    }
    private let state = Locked(Supervision())
    private let queue = DispatchQueue(label: "shellforge.supervisor")

    public init(python: URL, daemonDir: URL, support: ShellforgeSupport = ShellforgePaths.current, socketPath: String? = nil, hookPort: Int? = nil, arguments: [String]? = nil, logURL: URL? = nil, adoptedProbeInterval: TimeInterval = 5, findRunning: @escaping @Sendable (_ socketPath: String) -> RunningHelper? = { RunningHelper.probe(socketPath: $0) }, replaceGrace: TimeInterval = DaemonSupervisor.replaceGracePeriod, bindDeadline: TimeInterval = DaemonSupervisor.bindDeadline, stopGrace: TimeInterval = DaemonSupervisor.stopGracePeriod, backoff: @escaping @Sendable (_ attempt: Int) -> TimeInterval = { Backoff.delay(attempt: $0) }, recordError: @escaping @Sendable (_ message: String) -> Void = { ErrorLogging.record("daemon", $0) }, onStateChange: @escaping @Sendable (State) -> Void) {
        self.python = python; self.daemonDir = daemonDir; self.supportDirectory = support.folder; self.socketPath = socketPath ?? support.socketPath; self.hookPort = hookPort ?? support.hookPort; self.arguments = arguments; self.logURL = logURL ?? support.daemonLogURL; self.adoptedProbeInterval = adoptedProbeInterval; self.findRunning = findRunning; self.replaceGrace = replaceGrace; self.bindDeadline = bindDeadline; self.stopGrace = stopGrace; self.backoff = backoff; self.recordError = recordError; self.onStateChange = onStateChange
    }

    public func start() {
        queue.async {
            self.state.withLock { $0.stopping = false }
            self.truncateLog()
            self.launch()
        }
    }

    /// One launch's worth of log, not a forever-growing file: the log exists so the banner's
    /// "see …/shellforged.log" can be acted on, and a crash loop's last output is what matters.
    ///
    /// Emptied in place, never replaced: a daemon that already has the file open (an orphan about
    /// to be adopted, or one still exiting) would otherwise keep writing into an unlinked inode.
    private func truncateLog() {
        makeLogFolder()
        let fd = open(logURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        if fd >= 0 { close(fd) }
    }

    /// Without it the helper still starts, with no log of its own (`openLog`).
    private func makeLogFolder() {
        do {
            try FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            daemonLog.error("Making the helper's log folder failed: \(String(describing: error))")
        }
    }

    /// Append-mode handle for the child's stdout+stderr. `O_APPEND` makes every write land at the
    /// end of the file, so a second writer (an adopted daemon's) cannot overwrite the child's lines.
    /// `nil` (unwritable support directory, a read-only volume) means the child inherits our own
    /// descriptors, exactly as before — a daemon that runs without a log is far better than one
    /// that cannot be started at all.
    private func openLog() -> FileHandle? {
        makeLogFolder()
        let fd = open(logURL.path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
        return fd >= 0 ? FileHandle(fileDescriptor: fd, closeOnDealloc: true) : nil
    }

    /// How long `stop()` waits for the daemon to act on SIGTERM before resorting to SIGKILL.
    public static let stopGracePeriod: TimeInterval = 2

    /// Synchronous with respect to termination: when this returns, the daemon process is gone.
    /// `AppController.shutdown()` calls it from `applicationWillTerminate(_:)`, where merely
    /// *enqueueing* a `terminate()` loses the race with AppKit tearing the app down — and an
    /// orphaned daemon still holding the socket makes the next launch refuse to start.
    /// Must not be called from `queue` itself (`queue.sync` would deadlock); nothing in this type
    /// does, `stop()` is only ever called from outside.
    public func stop() {
        let victims = queue.sync {
            let victims = state.withLock { state in
                state.stopping = true
                state.scheduled += 1
                let victims = (state.process.map { [$0] } ?? []) + state.abandoned
                state.process = nil; state.abandoned = []
                return victims
            }
            onStateChange(.stopped)
            return victims
        }
        let running = victims.filter(\.isRunning)
        guard !running.isEmpty else { return }
        running.forEach { $0.terminate() }
        // Each child's termination handler ends its wait, with a deadline rather than
        // `waitUntilExit()`: a daemon that ignored SIGTERM would otherwise hang the quit forever.
        // After the grace period it gets SIGKILL, which the kernel always delivers.
        let deadline = DispatchTime.now() + stopGrace
        let stuck = running.filter { !$0.waitForExit(until: deadline) }
        guard !stuck.isEmpty else { return }
        stuck.forEach { $0.kill() }
        let killDeadline = DispatchTime.now() + Self.killGracePeriod
        for child in stuck { _ = child.waitForExit(until: killDeadline) }
    }

    /// How long `stop()` waits after SIGKILL for the kernel to report the exit.
    static let killGracePeriod: TimeInterval = 0.5

    /// Sessions come from the app (`sessions.update`), so no iTerm2 cookie is asked for.
    /// The helper keeps its own files (`daemon.json`, `helper-python`) in `supportDirectory`.
    /// `--app-pid` is this process: the helper answers the app's methods only on a connection from
    /// it (by the socket's peer pid), and quits when it exits, so a later launch never adopts a
    /// helper that trusts a pid that is no longer the app; it starts its own.
    static func arguments(supportDirectory: URL, socketPath: String, hookPort: Int, appPid: Int32 = getpid()) -> [String] {
        interpreterFlags + ["-m", "shellforged", "run", "--support-dir", supportDirectory.path, "--socket", socketPath,
                            "--hook-port", String(hookPort), "--app-pid", String(appPid)]
    }

    /// The helper runs isolated from the user's Python setup, as `shellforge-run` does. `-E` ignores
    /// every `PYTHON*` variable: a `PYTHONPATH` or `PYTHONSTARTUP` in the login environment would
    /// otherwise run code of its own inside the helper. `-s` leaves out the user's site-packages,
    /// which the helper does not need: it uses the standard library only (`--session-source iterm`,
    /// which needs `iterm2`, is for a helper run by hand). Its own package is found as `-m` finds one,
    /// in the working folder, which `launch()` sets to `daemonDir`; `-I` would leave that folder out.
    /// `-B` because that folder is inside the signed app bundle, where a `__pycache__` written on each
    /// launch breaks the bundle's signature (`codesign --verify --deep --strict`); `-u` so the log has
    /// each line as it is written.
    static let interpreterFlags = ["-E", "-s", "-B", "-u"]

    /// The app's environment minus its launch identity (`LoginEnvironment.forChildren`): a child that
    /// inherited `__CFBundleIdentifier` or `XPC_*` would check in with LaunchServices as Shellforge.
    /// Python's own settings are in `interpreterFlags`, since `-E` reads none from here.
    static func daemonEnvironment(inheriting inherited: [String: String]) -> [String: String] {
        LoginEnvironment.forChildren(inherited)
    }

    private func launch() {
        onStateChange(.starting)
        let child: RunningChild
        do {
            child = try ChildProcess.launch(python.path, arguments ?? Self.arguments(supportDirectory: supportDirectory, socketPath: socketPath, hookPort: hookPort),
                                            environment: Self.daemonEnvironment(inheriting: ProcessInfo.processInfo.environment),
                                            directory: daemonDir.path, output: openLog()) { [weak self] child, status in
                // At once, not on the queue: its pid is free for another process from now on.
                HelperTrust.ended(child.pid)
                self?.queue.async { [weak self] in self?.exited(child, status: status) }
            }
        } catch {
            recordFailure(message: error.localizedDescription)
            return
        }
        // Before `.listening`, the first the app connects on: only this helper is handed secrets.
        HelperTrust.started(child.pid)
        // One that already ended may have been forgotten before it was added.
        if child.waitForExit(until: .now()) { HelperTrust.ended(child.pid) }
        state.withLock { $0.process = child; $0.startedAt = Date() }
        onStateChange(.running(pid: child.pid))
        awaitListening(child)
    }

    /// Probes the socket until the child accepts on it, then reports `.listening`. A daemon binds
    /// its socket only once Python has imported its modules and started asyncio, a tenth of a second
    /// or more after the spawn: an app that connected on `.running` met a missing socket, said
    /// "Reconnecting to Shellforge’s helper…" on every launch and waited out a one-second backoff for
    /// its first snapshot. A probe is a bare `connect()`, so asking often costs nothing; after the
    /// first few seconds a child that is still not listening is asked less often, and one that is
    /// not listening by `bindDeadline` is a failed launch. A child that exits first is
    /// `exited(_:)`'s, which cancels the probe.
    private func awaitListening(_ child: RunningChild, since spawn: Date = Date()) {
        let elapsed = Date().timeIntervalSince(spawn)
        schedule(after: elapsed < 5 ? 0.02 : 0.5) { supervisor in
            guard supervisor.state.withLock({ child === $0.process }) else { return }
            if SocketProbe.isLive(path: supervisor.socketPath) { supervisor.onStateChange(.listening(pid: child.pid)) }
            else if Date().timeIntervalSince(spawn) >= supervisor.bindDeadline { supervisor.abandon(child) }
            else { supervisor.awaitListening(child, since: spawn) }
        }
    }

    /// Ends a child that never opened its socket and fails the launch, so it is restarted through
    /// the same backoff, and named in the same banner, as a child that exits. It is no longer
    /// `process` before it is ended, so its own exit is not counted a second time; it is kept in
    /// `abandoned` until `exited(_:)` hears it is gone, so a `stop()` meanwhile still waits for it.
    private func abandon(_ child: RunningChild) {
        state.withLock { $0.process = nil; $0.abandoned.append(child) }
        child.terminate()
        // One stuck where SIGTERM is not acted on gets SIGKILL after the grace `stop()` gives.
        queue.asyncAfter(deadline: .now() + stopGrace) {
            if child.isRunning { child.kill() }
        }
        recordFailure(message: "did not open its socket within \(Int(bindDeadline.rounded())) s")
    }

    /// Not `private`, so a test can hand it a foreign child to prove the guard below. The app
    /// calls it only from `launch()`'s `terminationHandler`, always on `queue`; that test calls it
    /// from its own thread, which `state`'s lock makes safe.
    func exited(_ proc: RunningChild, status: Int32) {
        let supervised = state.withLock { state in
            // Reaped: an abandoned child leaves nothing for `stop()` to wait for.
            state.abandoned.removeAll { $0 === proc }
            // `proc` is whichever child's `terminationHandler` fired; a `launch()` since it started
            // (a restart, an adoption handoff) can have moved `process` on before its callback
            // runs. Without this guard, that stale callback would restart or adopt on top of the
            // process that already replaced it.
            guard !state.stopping, proc === state.process else { return false }
            // A child that exits before it listens leaves its socket probe behind.
            state.scheduled += 1
            return true
        }
        guard supervised else { return }
        // A daemon that refused to start because one is already running is not a crash: the app
        // wants *that* daemon. Restarting instead is what produced the "Daemon keeps exiting"
        // loop, since every retry hit the same live socket.
        if status == Self.alreadyRunningExitStatus { adoptOrReplace(); return }
        state.withLock { if Date().timeIntervalSince($0.startedAt) > 60 { $0.attempt = 0 } }
        recordFailure(message: "exited with status \(status)")
    }

    /// How long a replaced helper has to end on SIGTERM before SIGKILL. Its graceful end stops its
    /// tunnels and leaves the keep-running ones in the ledger (`tunnels.json`) for the next helper to
    /// take back; that can take a few seconds while each ssh is asked to stop.
    public static let replaceGracePeriod: TimeInterval = 10

    /// The helper serving the socket is adopted, unless it speaks an older protocol than this app:
    /// that one (protocol 2 and before) has no pid check, so it is ended and this app's own started,
    /// with no "another version" banner. Its keep-running tunnels survive in the ledger, and the
    /// new helper adopts them as it would after any restart.
    private func adoptOrReplace() {
        guard let running = findRunning(socketPath), running.isOlder else { adopt(); return }
        daemonLog.notice("Replacing a helper that speaks protocol \(running.protocolVersion) (this app \(DaemonProtocol.version)), pid \(running.pid)")
        onStateChange(.starting)
        Darwin.kill(running.pid, SIGTERM)
        awaitGone(running.pid, since: Date(), killed: false)
    }

    /// Waits for a replaced helper to exit, then launches this app's own. One still there after
    /// `replaceGrace` gets SIGKILL; the ledger it last wrote still lists its tunnels, and the next
    /// helper ends the ones that do not keep running.
    private func awaitGone(_ pid: pid_t, since: Date, killed: Bool) {
        schedule(after: 0.05) { supervisor in
            if Self.hasExited(pid) { supervisor.launch(); return }
            let elapsed = Date().timeIntervalSince(since)
            if !killed, elapsed >= supervisor.replaceGrace {
                Darwin.kill(pid, SIGKILL)
                supervisor.awaitGone(pid, since: since, killed: true)
            } else if killed, elapsed >= supervisor.replaceGrace + Self.killGracePeriod * 4 {
                // Not gone even after SIGKILL: launch anyway; it exits 3 again while the old one
                // holds the socket, and is adopted or replaced by the same path.
                supervisor.launch()
            } else {
                supervisor.awaitGone(pid, since: since, killed: killed)
            }
        }
    }

    /// Gone, or a zombie its parent has not reaped yet: either way it has run its last code.
    static func hasExited(_ pid: pid_t) -> Bool {
        if Darwin.kill(pid, 0) != 0 { return errno == ESRCH }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size && info.pbi_status == UInt32(SZOMB)
    }

    private func adopt() {
        state.withLock { $0.attempt = 0; $0.process = nil }
        onStateChange(.adopted)
        scheduleAdoptedProbe()
    }

    /// Adoption gives up the termination callback that tells us an owned daemon died, so the only
    /// way to notice an adopted one going away is to ask the socket. When it stops answering we
    /// take over and start our own.
    private func scheduleAdoptedProbe() {
        schedule(after: adoptedProbeInterval) { supervisor in
            if SocketProbe.isLive(path: supervisor.socketPath) { supervisor.scheduleAdoptedProbe() } else { supervisor.launch() }
        }
    }

    /// Shared bookkeeping for the "process never started" (`launch()`'s `catch`), "process started
    /// then exited" (`exited()`) and "process never listened" (`abandon(_:)`) failure paths, so all
    /// escalate the same attempt counter and backoff delay instead of the launch-failure path
    /// retrying forever at `Backoff.delay(0)`.
    private func recordFailure(message: String) {
        let attempt = state.withLock { $0.attempt += 1; return $0.attempt }
        // From the second attempt on: one failure that a restart mends is not a problem. Without
        // the attempt number, so the error log writes a helper that keeps failing the same way once.
        if attempt >= 2 {
            recordError("The helper stopped or didn’t start, again: \(message)")
        }
        onStateChange(.failed(attempt: attempt, message: message))
        schedule(after: backoff(attempt - 1)) { $0.launch() }
    }

    /// Runs `action` on `queue` after `delay`, unless the supervisor is stopping by then or the
    /// action has been cancelled (see `Supervision.scheduled`) — and replaces any still waiting.
    private func schedule(after delay: TimeInterval, _ action: @escaping @Sendable (DaemonSupervisor) -> Void) {
        guard let token = state.withLock({ state -> Int? in
            guard !state.stopping else { return nil }
            state.scheduled += 1
            return state.scheduled
        }) else { return }
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.state.withLock({ !$0.stopping && $0.scheduled == token }) else { return }
            action(self)
        }
    }
}
