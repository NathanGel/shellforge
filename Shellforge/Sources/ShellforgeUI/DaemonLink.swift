import Combine
import Foundation
import ShellforgeCore

/// The app's one link to its helper: the daemon process, the socket to it, what it has said about
/// the sessions, and the tabs last sent to it. Every window's sidebar observes it.
@MainActor
public final class DaemonLink: ObservableObject {
    @Published public private(set) var status: HelperStatus = .starting
    /// The last tunnel call the helper refused, as the sidebar's error banner says it.
    @Published public private(set) var tunnelError: String?
    /// The last launch the helper couldn't be armed for, as the sidebar's error says it: that agent's
    /// `shellforge-run` will find nothing and say so in its tab. Cleared by the next launch armed.
    @Published public private(set) var launchError: String?
    /// Each tunnel call's outcome once, as it happens: a window opened later hears none of the old.
    private let outcomes = PassthroughSubject<TunnelOutcome, Never>()
    public var tunnelOutcomes: AnyPublisher<TunnelOutcome, Never> { outcomes.eraseToAnyPublisher() }
    @Published public private(set) var store = SessionStore()

    private let support: ShellforgeSupport
    private let socketPath: String
    private let daemonDir: URL?
    private let findPython: @Sendable () -> URL?
    private let reports: @MainActor () -> [SessionReport]
    /// The login shell's environment, which tunnels start with: the helper has none of its own.
    private let environment: @Sendable () -> [String: String]
    /// Whether the helper on the socket may be handed a secret: one this app launched
    /// (`HelperTrust`), unless a test says otherwise for its fake server.
    private let trustsHelper: @Sendable (pid_t) -> Bool
    private var supervisor: DaemonSupervisor?
    private var connection: DaemonConnection?
    private var client: DaemonClient?
    private var startup: Task<Void, Never>?
    private var running = false
    /// The list the attached daemon last took; nil when it must be sent whatever it holds.
    private var lastSent: [SessionReport]?
    private var sending = false
    /// The attached client when it turned out not to take lists (`sessions.update` unknown to it).
    private weak var refused: DaemonClient?
    /// The windows that show a tunnel's traffic now — its row in Sessions or the SSH panel — while a
    /// sidebar can be seen: the helper runs `nettop` for it only then (`tunnels.watchTraffic`).
    private lazy var trafficViewers = PanelViewers { [weak self] _ in self?.trafficMayHaveChanged() }
    /// What the attached helper was last told of the traffic being shown; nil when nothing yet.
    private var trafficSent: Bool?
    private var trafficSending = false

    /// `support` is the helper's folder, socket and port: the app's own (`ShellforgePaths.current`)
    /// unless given; `socketPath`, a test's socket in place of the folder's.
    public init(support: ShellforgeSupport = ShellforgePaths.current, socketPath: String? = nil, daemonDir: URL?,
                findPython: @escaping @Sendable () -> URL?, reports: @escaping @MainActor () -> [SessionReport],
                environment: @escaping @Sendable () -> [String: String] = { [:] },
                trustsHelper: @escaping @Sendable (pid_t) -> Bool = HelperTrust.isLaunchedHelper) {
        self.support = support
        self.socketPath = socketPath ?? support.socketPath
        self.daemonDir = daemonDir
        self.findPython = findPython
        self.reports = reports
        self.environment = environment
        self.trustsHelper = trustsHelper
    }

    /// Looks for Python off the main thread — a login shell and a check per candidate — then starts
    /// the helper with it; the connection follows once the helper listens.
    public func start() {
        guard !running else { return }
        running = true
        guard let daemonDir, FileManager.default.fileExists(atPath: daemonDir.appendingPathComponent("shellforged/__main__.py").path) else {
            status = .helperMissing
            return
        }
        let findPython = self.findPython, support = self.support, socketPath = self.socketPath
        startup = Task { [weak self] in
            let found = await BackgroundWork.run { findPython() }
            guard let self, !Task.isCancelled, running else { return }
            guard let python = found else { status = .pythonMissing; return }
            supervisor = DaemonSupervisor(python: python, daemonDir: daemonDir, support: support, socketPath: socketPath) { [weak self] state in
                Task { @MainActor in self?.supervisorChanged(state) }
            }
            supervisor?.start()
        }
    }

    /// Closes the socket, then stops the helper this app started: an orphan holding the socket
    /// would be adopted by the next launch whatever version it is.
    public func shutdown() {
        running = false
        startup?.cancel()
        connection?.stop()
        connection = nil
        supervisor?.stop()
        supervisor = nil
    }

    /// Reads `reports()` and sends it when it differs from the last list the daemon took. One send
    /// is in flight at a time; a change made meanwhile goes when it returns. A title spinner's next
    /// frame alone is no change (`SessionReport.sameForHelper`).
    public func reportsMayHaveChanged() {
        guard let client, client !== refused, !sending else { return }
        let current = reports()
        guard !SessionReport.sameForHelper(lastSent, current) else { return }
        sending = true
        Task {
            do {
                try await client.updateSessions(current)
                if self.client === client { lastSent = current }
                sending = false
                // A change made while this one was in flight.
                reportsMayHaveChanged()
            } catch {
                // Not retried at once: a list refused every time would be resent for good. The next
                // change, tick or connection sends it again.
                sending = false
                lastSent = nil
                if let error = error as? DaemonError, error.isMismatch, self.client === client {
                    refused = client
                    status = .helperMismatch
                }
            }
        }
    }

    public func markSeen(task: UUID) {
        guard let client else { return }
        Task { _ = try? await client.markSeen(task: task) }
    }

    public func markSeen(sessions: [String]) {
        guard let client, !sessions.isEmpty else { return }
        Task { _ = try? await client.markSeen(sessions: sessions) }
    }

    /// Starts `alias`'s tunnel with the login environment, read off the main thread — the first
    /// read asks a login shell. Its state comes back as `tunnel.changed`.
    public func startTunnel(alias: String, keepRunning: Bool) {
        guard let client else { return }
        let environment = self.environment
        tunnelCall("start", alias, client) {
            let variables = await BackgroundWork.run { environment() }
            _ = try await client.startTunnel(alias: alias, environment: variables, keepRunning: keepRunning)
        }
    }

    public func holdTunnel(alias: String, port: Int, bind: String?) {
        guard let client else { return }
        tunnelCall("watch", alias, client) { _ = try await client.holdTunnel(alias: alias, port: port, bind: bind) }
    }

    public func stopTunnel(alias: String) {
        guard let client else { return }
        tunnelCall("stop", alias, client) { _ = try await client.stopTunnel(alias: alias) }
    }

    /// A window shows a tunnel's traffic until the viewer is released, or goes.
    public func watchTraffic() -> PanelViewer { trafficViewers.register() }

    /// The host's word: whether a sidebar that can be seen shows Sessions or SSH, where tunnels are.
    public func setTrafficVisible(_ visible: Bool) { trafficViewers.setVisible(visible) }

    /// Tells the attached helper whether the traffic is shown, when that differs from what it was
    /// last told. One call is in flight at a time; a change made meanwhile goes when it returns. An
    /// older helper doesn't know the call and samples as it always did: its refusal is no error.
    private func trafficMayHaveChanged() {
        let shown = trafficViewers.count > 0 && trafficViewers.visible
        guard let client, !trafficSending, trafficSent != shown else { return }
        trafficSending = true
        Task {
            _ = try? await client.watchTraffic(shown)
            trafficSending = false
            if self.client === client { trafficSent = shown }
            trafficMayHaveChanged()
        }
    }

    /// Arms `agentId`'s launch in the tab `session` with `environment`, secrets included, for the
    /// `shellforge-run` typed there to take. A refusal, or no helper to ask, is the sidebar's error.
    public func armLaunch(session: String, agentId: String, environment: [String: String]) {
        guard let client else {
            // As `DaemonError.userMessage` says a client with no connection.
            launchError = "Couldn’t start \(agentId): Shellforge’s helper isn’t connected."
            return
        }
        Task {
            do {
                try await client.armLaunch(session: session, agentId: agentId, environment: environment)
                guard self.client === client else { return }
                launchError = nil
            } catch {
                guard self.client === client else { return }
                launchError = Self.launchMessage(agentId, error)
                if let error = error as? DaemonError, error.isMismatch {
                    refused = client
                    status = .helperMismatch
                }
            }
        }
    }

    nonisolated static func launchMessage(_ agentId: String, _ error: Error) -> String {
        "Couldn’t start \(agentId): \(reason(error))"
    }

    /// What the banner says of a failed tunnel call (`reason`).
    nonisolated static func tunnelMessage(_ verb: String, _ alias: String, _ error: Error) -> String {
        "Couldn’t \(verb) tunnel \(alias): \(reason(error))"
    }

    /// Why a call failed, as a banner says it: a `DaemonError` — the helper's refusal, or the
    /// client's own word for a lost connection, "isn't connected" — in the words its code has
    /// (`DaemonError.userMessage`); a cancelled call or an unreadable reply as what it is; an error
    /// with words of its own in them; and anything else plainly as the connection dropping. Never
    /// "The operation couldn't be completed".
    nonisolated static func reason(_ error: Error) -> String {
        switch error {
        case let error as DaemonError: error.userMessage
        case is CancellationError: "the call was cancelled."
        case is DecodingError: "the helper’s reply couldn’t be read."
        case let worded as LocalizedError where worded.errorDescription != nil: worded.errorDescription!
        default: "the connection to Shellforge’s helper dropped."
        }
    }

    /// A tunnel call, its refusal said rather than dropped; a helper this app cannot speak to is a
    /// mismatch, as a refused session list is. Not retried: the next click is the retry.
    private func tunnelCall(_ verb: String, _ alias: String, _ client: DaemonClient, _ call: @escaping @MainActor () async throws -> Void) {
        Task {
            do {
                try await call()
                // A reply from a helper since replaced is about a connection that is gone.
                guard self.client === client else { return }
                tunnelError = nil
                outcomes.send(TunnelOutcome(alias: alias, error: nil))
            } catch {
                guard self.client === client else { return }
                let message = Self.tunnelMessage(verb, alias, error)
                tunnelError = message
                outcomes.send(TunnelOutcome(alias: alias, error: message))
                if let error = error as? DaemonError, error.isMismatch {
                    refused = client
                    status = .helperMismatch
                }
            }
        }
    }

    /// Whether the connection's retry loop is running: a test reads it.
    var isConnecting: Bool { connection?.isRunning == true }

    func supervisorChanged(_ state: DaemonSupervisor.State) {
        switch state {
        case .listening, .adopted:
            if connection == nil {
                connection = DaemonConnection(socketPath: socketPath,
                    onClient: { [weak self] in self?.attached($0) },
                    onStatus: { [weak self] in self?.connectionSaid($0) },
                    onEvent: { [weak self] in self?.store.apply($0) },
                    refusalGrace: state == .adopted ? DaemonConnection.adoptedRefusalGrace : .zero,
                    trustsPeer: trustsHelper)
            }
            connection?.start()
        // One failure is a restart in progress; from the second on the helper is stuck. Either way
        // there is no helper to connect to until the supervisor says one listens again, which
        // starts the connection afresh.
        case .failed(let attempt, let message):
            connection?.stop()
            if attempt >= 2 { status = .helperFailing(message) }
        case .starting, .running, .stopped: break
        }
    }

    /// What the connection says about the helper, except where the link knows better: a helper that
    /// keeps stopping stays said between its restarts, and one that refused the list stays a mismatch.
    func connectionSaid(_ said: HelperStatus) {
        if case .helperFailing = status, said == .helperUnreachable { return }
        if said == .connected, let refused, refused === client { return }
        status = said
    }

    /// A new connection knows nothing this one sent; a lost one leaves no status worth showing.
    private func attached(_ client: DaemonClient?) {
        self.client = client
        lastSent = nil
        trafficSent = nil
        if client == nil { store = SessionStore() } else { reportsMayHaveChanged(); trafficMayHaveChanged() }
    }
}

extension DaemonLink: SessionFeed {
    public var statusPublisher: AnyPublisher<HelperStatus, Never> { $status.eraseToAnyPublisher() }
    public var storePublisher: AnyPublisher<SessionStore, Never> { $store.eraseToAnyPublisher() }
    public var tunnelOutcomePublisher: AnyPublisher<TunnelOutcome, Never> { tunnelOutcomes }
    /// From the next change on: a window opened later doesn't say an old launch's failure.
    public var launchErrorPublisher: AnyPublisher<String?, Never> { $launchError.dropFirst().eraseToAnyPublisher() }
}
