import Combine
import Foundation
import ShellforgeCore

/// One terminal window, as the sidebar sees it. iTerm2 implements it in-process
/// (`iTermShellforgeHost`); the tests use a fake.
@MainActor
public protocol TerminalHost: AnyObject {
    var tabs: [TabSnapshot] { get }
    var selectedTabId: String? { get }
    /// Called whenever a tab opens, closes, is renamed or is selected — by the sidebar or by iTerm2.
    var onChange: (@MainActor () -> Void)? { get set }
    /// Called with a task's title when its tab opened but the pane beside it could not.
    var onSplitRefused: (@MainActor @Sendable (String) -> Void)? { get set }
    func select(tab id: String)
    /// Opens a tab in `directory`, running the login shell, tagged with the task and project, and
    /// selects it. `command` is typed into its shell once it starts: the task's agent. `environment`
    /// is set in that shell first: the project's running tunnels' ports.
    /// `launch` is what started the agent (`AgentLaunch.make`), nil for a plain shell. Its
    /// environment, secrets included, is armed for the new session (`DaemonLink.armLaunch`) before
    /// `command` is typed; its `typedPrompt`, when there is one, is pasted once the agent is ready
    /// (`TypedPromptDriver`), and an agent that exits first is told to `SidebarModel.typedPromptAbandoned`.
    func openTab(in directory: String, taskId: UUID, projectId: UUID, title: String, command: String?, environment: [String: String],
                 beside: String?, launch: AgentLaunch?)
    /// Closes every tab tagged with the task, in every window — what removing it starts with. True
    /// once none is left open.
    func closeTabs(ofTask id: UUID) -> Bool
    /// Opens a tab of no task and no project in `directory`, running the login shell, and selects it.
    func openPlainTab(in directory: String)
    /// Opens a tab of no task in `directory`, typing `command` into its shell, and selects it.
    /// `panel` tags it with the panel that opened it (`ShellforgeTags.panel`), nil for none.
    func openTab(in directory: String, title: String, command: String, panel: PanelTab?)
    /// Opens a tab of no task in `directory` whose own command is `running` (`FileCommand.argv` with
    /// the login shell): nothing is typed. Tagged with `panel`, and selected.
    func openTab(in directory: String, title: String, running: FileCommand, panel: PanelTab)
    /// Opens a terminal row's tab: a plain shell in `directory`, tagged with the terminal and its
    /// project, and selects it.
    func openTab(in directory: String, terminalId: UUID, projectId: UUID, title: String)
    /// Closes every tab of the terminal, in every window. True once none is left open.
    func closeTabs(ofTerminal id: UUID) -> Bool
    /// Closes the tab holding session `id`, as iTerm2's Close Tab does: a running job asks first.
    /// True once it closed.
    @discardableResult func close(tab id: String) -> Bool
    /// How many panes tagged with the task every window holds.
    func paneCount(ofTask id: UUID) -> Int
    /// Closes the pane of session `id` — the tab's focused pane when the row was drawn — as iTerm2's
    /// Close does: a running job asks first. True once it closed.
    @discardableResult func closePane(ofTab id: String) -> Bool
}

extension TerminalHost {
    /// A task's tab with nothing beside its agent.
    func openTab(in directory: String, taskId: UUID, projectId: UUID, title: String, command: String?, environment: [String: String]) {
        openTab(in: directory, taskId: taskId, projectId: projectId, title: title, command: command, environment: environment, beside: nil,
                launch: nil)
    }

    /// A tab of no task and no panel: a tunnel answered in a tab.
    func openTab(in directory: String, title: String, command: String) {
        openTab(in: directory, title: title, command: command, panel: nil)
    }
}

/// The draft's agent's CLI was not on the login shell's `PATH` when Create ran.
public struct AgentNotInstalled: Error, Equatable, LocalizedError {
    public let agent: String
    public var errorDescription: String? { "\(agent) isn’t installed. Install it, then click Reload in Settings › Core › Environment." }
}

/// A create submitted after its project was removed, in another window.
public struct ProjectGone: Error, Equatable, LocalizedError {
    public init() {}
    public var errorDescription: String? { "The project was removed." }
}

/// What the sidebar needs from the helper: its status, what the daemon says about the sessions,
/// and where to say a task or a terminal was seen. `DaemonLink` is the app's; the tests use a fake.
@MainActor
public protocol SessionFeed: AnyObject {
    var statusPublisher: AnyPublisher<HelperStatus, Never> { get }
    var storePublisher: AnyPublisher<SessionStore, Never> { get }
    /// Each tunnel call's outcome, once, as it happens: a refusal is said as the sidebar's error,
    /// and the same tunnel's next success clears it.
    var tunnelOutcomePublisher: AnyPublisher<TunnelOutcome, Never> { get }
    /// The last launch the helper couldn't be armed for, in a sentence with no secret in it; nil
    /// once the next one is armed.
    var launchErrorPublisher: AnyPublisher<String?, Never> { get }
    func markSeen(task: UUID)
    /// A terminal's tabs, by their sessions: they carry no task.
    func markSeen(sessions: [String])
    func startTunnel(alias: String, keepRunning: Bool)
    func stopTunnel(alias: String)
    func holdTunnel(alias: String, port: Int, bind: String?)
    /// A window shows a tunnel's traffic until the viewer returned is released, or goes: the helper
    /// counts it only while one does.
    func watchTraffic() -> PanelViewer
}

/// The sidebar's state for one window: the shared workspace, this window's tabs, and which task is
/// shown. git work — a checkout and the repository's hooks — runs off the main thread; its result is
/// applied back on it.
@MainActor
public final class SidebarModel: ObservableObject {
    /// What the sidebar draws. Not `@Published`: a change only to the title of a tab no row draws
    /// is stored without announcing it (`rebuildTree`), so a spinner in a background task's tab
    /// does not redraw the sidebar. A later redraw reads the stored titles.
    public private(set) var tree = SidebarTree(projects: [], otherTabs: [])
    /// What `rows` draws beyond the tree — the current tab's highlight and the dividers — as of the
    /// last refresh: published so a change to either redraws, as the tree's does.
    @Published private(set) var drawnTabId: String?
    @Published private(set) var drawnDividers: [SidebarDivider] = []
    /// The order being rearranged, held until Done (SidebarModel+Rearrange.swift); nil outside the mode.
    @Published public internal(set) var rearrange: RearrangeDraft?
    @Published public internal(set) var selectedTaskId: UUID?
    /// The Sessions panel's filter, this window's alone; off by default and never saved.
    @Published public var rowFilter = RowFilter()
    /// The terminal row shown, when the selected tab is a terminal's (Terminals/).
    @Published public internal(set) var selectedTerminalId: UUID?
    /// The last action's failure, in words the user can act on; cleared by the next success. Each
    /// one shown also goes in the error log.
    @Published public var lastError: String? {
        didSet { if let lastError { ErrorLogging.record("sidebar", lastError) } }
    }
    /// What is being done right now, such as "Creating Fix login…"; nil when idle.
    @Published public private(set) var working: String?
    /// What a finished action came to, such as "main is already up to date."; clears itself after
    /// `noticeLifetime` (SidebarModel+PullDefault.swift).
    @Published public internal(set) var notice: String?
    var noticeLifetime: Duration = .seconds(6)
    /// How a notice waits out its lifetime: the clock, unless a test holds the timers itself.
    var noticeWait: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    /// Which notice is up: a notice's timer clears only its own, not the same words said again.
    var noticeGeneration = 0
    /// The pull failure last said, and whose: that project's next good pull clears it while it is
    /// still the error shown. Owned, not matched by words: two projects can fail in the same ones.
    var shownPullError: (project: UUID, text: String)?
    /// Each project's default branch, read with its provider, for the menu's "Pull main".
    @Published var defaultBranches: [UUID: String] = [:]
    /// Each task's lines against its base, for its VS Code badge (SidebarModel+Diffs.swift).
    @Published public internal(set) var diffs: [UUID: DiffStat] = [:]
    /// Where they are read: the one every window shares, unless a test hands in its own.
    lazy var diffStats = DiffStats.shared(launcher: launcher)
    /// Where each project's provider and default branch are read: shared by every window.
    lazy var repositoryFacts = Self.sharedRepositoryFacts(launcher: launcher)
    var readingDiffs = false
    /// Each task whose VS Code badge is on screen, counted by its badges' appearances; nil until
    /// one has appeared (SidebarModel+Diffs.swift).
    var diffBadgesOnScreen: [UUID: Int]?
    /// What the daemon says about the sessions: every dot is read from it.
    @Published public private(set) var sessions = SessionStore()
    /// How far the chain to the helper reaches; the sidebar says it while it is a problem.
    @Published public private(set) var helper: HelperStatus = .starting
    /// Said while the login shell's environment could not be read and a fallback PATH is used (PRD E6).
    @Published public private(set) var environmentWarning: String?
    /// Where each project's code lives, for its row's mark; read from git off the main thread.
    @Published public private(set) var providers: [UUID: Provider] = [:]
    /// How each project's repository names its branches, when it says or shows it; read with the
    /// provider (`BranchConventionDetector`).
    @Published public private(set) var branchConventions: [UUID: BranchConvention] = [:]
    /// Each task row's removal: running, or why the last one stopped — in every window, from the
    /// board they share.
    public var removals: [UUID: RowRemoval] { removalBoard.removals }
    /// Where Remove asks its questions; the app hands in its `WarningPrompter`, tests a script.
    public var prompter: Prompter = NullPrompter()
    /// Keyboard commands that need one of the sidebar's sheets (SidebarCommands.swift).
    public let sheetRequests = PassthroughSubject<SidebarSheetRequest, Never>()
    /// After Settings' Reload: the app tells every window's sidebar, as the launcher is shared.
    public var onEnvironmentReloaded: (@MainActor () -> Void)?
    let removalBoard: RemovalBoard
    private var boardSubscription: AnyCancellable?
    /// How many projects' providers have been looked up, for the test that holds it to one each.
    private(set) var providerLookups = 0
    /// Projects whose provider is being looked up now.
    private var detecting: Set<UUID> = []

    let host: TerminalHost
    let document: WorkspaceDocument
    let launcher: CommandLauncher
    /// The agents New Task offers; Settings › Agents' changes come in through `reloadAgents`.
    @Published public private(set) var agents: [AgentDefinition]
    /// The agents whose CLIs were found on `PATH` at the last look (`refreshInstalledAgents`): the
    /// footer leaves out a vendor you don’t use. Empty until the first look.
    @Published public internal(set) var installedAgents: Set<SessionAgent> = []
    /// Counts the looks `refreshInstalledAgents` starts: only the latest one's answer is published,
    /// so an older look that finishes last never undoes a newer one (as `CommandLauncher.reload`).
    var installedAgentsGeneration = 0
    /// The home folder whose `~/.claude` says Claude Code is in use even when it is not on `PATH`.
    let home: URL
    /// The last `environmentChanged` read, with its look for the installed agents: a test waits for
    /// it so that look cannot land in the middle of its own.
    private(set) var environmentRead: Task<Void, Never>?
    /// The ids of the ready-made agents among them: shipped whether or not their CLIs are installed,
    /// so New Task doesn't name each one that isn't.
    public private(set) var readyMadeAgents: Set<String>
    /// Where the agents' secrets are read at launch, off the main actor: the app's is `Keychain.shared`.
    let secrets: any SecretStore & Sendable
    /// What the app bundle gives the agents: `shellforge-run`, for every agent that isn't built in.
    let tools: AgentTools
    /// An agent's model list, read off the main actor.
    let catalogue: @Sendable (AgentDefinition) throws -> [AgentModel]
    /// Read the saved Jira, GitLab and GitHub connections: the Keychain and the defaults. Always off
    /// the main actor: a Keychain read may wait for its prompt. The app hands in readers of its own
    /// suite; without, there are none (tests hand in their own).
    let jiraSettings: @Sendable () -> JiraConfig?
    let gitLabSettings: @Sendable () -> GitLabConfig?
    let gitHubSettings: @Sendable () -> GitHubConfig?
    /// Read Settings › Agents' saved defaults, for these agent ids; read as each sheet opens. The app
    /// reads its own suite; without, there are none.
    let readModelDefaults: @Sendable ([String]) -> [String: ModelPreference]
    /// The shown agents' saved defaults, by agent id.
    func modelDefaults() -> [String: ModelPreference] { readModelDefaults(agents.map(\.id)) }
    private var subscription: AnyCancellable?
    let feed: SessionFeed?
    private var feedSubscriptions: [AnyCancellable] = []

    // -- tunnels (SidebarModel+Tunnels.swift) --
    let sshConfig: SSHConfigSource
    /// The config's hosts by alias, as last read; nil until a project with tunnels asks for them.
    /// A change rebuilds the tree: an ssh tab whose host left the config lists under Other Tabs.
    @Published public internal(set) var sshHosts: [String: SSHHost]? {
        didSet { rebuildTree(document.workspace) }
    }
    var readingSSH = false
    /// Settings is reading the saved connections before it opens (`integrationSettings`).
    var openingSettings = false
    /// Config reads started, and the newest one whose hosts were kept (`beginSSHRead`).
    var sshReadsStarted = 0
    var sshReadApplied = 0
    /// What watches `~/.ssh` for the SSH panel: the folder itself and, when the config is a link,
    /// its target's. Empty until the panel first shows; they stop when the model goes.
    var sshWatchers: [FolderWatching] = []
    /// Makes one of `sshWatchers`; tests hand in their own.
    var makeSSHWatcher: () -> FolderWatching = { FolderWatcher(filter: { _, _ in true }) }
    /// The `.onLaunch` tunnels asked of the helper now connected; emptied when it goes.
    var launchRequested: Set<String> {
        get { LaunchStarts.shared(for: document).requested }
        set { LaunchStarts.shared(for: document).requested = newValue }
    }
    /// The tunnel error the banner shows, by its tunnel: that tunnel's next success clears it.
    private var shownTunnelError: (alias: String, message: String)?
    /// The launch error the banner shows: the next launch armed clears it, while it is still shown.
    private var shownLaunchError: String?
    /// The tab selected at the last refresh: moving to another is opening it.
    private var lastSelectedTab: String?

    public init(host: TerminalHost, document: WorkspaceDocument, launcher: CommandLauncher, feed: SessionFeed? = nil,
                agents: [AgentDefinition] = AgentPresets.all,
                catalogue: @escaping @Sendable (AgentDefinition) throws -> [AgentModel] = { _ in [] },
                jiraSettings: @escaping @Sendable () -> JiraConfig? = { nil },
                gitLabSettings: @escaping @Sendable () -> GitLabConfig? = { nil },
                gitHubSettings: @escaping @Sendable () -> GitHubConfig? = { nil },
                modelDefaults: @escaping @Sendable ([String]) -> [String: ModelPreference] = { _ in [:] },
                sshConfig: SSHConfigSource = .none, readyMade: Set<String> = [], secrets: any SecretStore & Sendable = MemorySecretStore(),
                tools: AgentTools = .none, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.host = host
        self.home = home
        self.sshConfig = sshConfig
        self.jiraSettings = jiraSettings
        self.gitLabSettings = gitLabSettings
        self.gitHubSettings = gitHubSettings
        readModelDefaults = modelDefaults
        removalBoard = RemovalBoard.shared(for: document)
        self.document = document
        self.launcher = launcher
        self.agents = agents
        self.readyMadeAgents = readyMade
        self.secrets = secrets
        self.tools = tools
        self.catalogue = catalogue
        self.feed = feed
        lastError = document.loadProblem
        host.onChange = { [weak self] in self?.refresh() }
        host.onSplitRefused = { [weak self] title in self?.lastError = "The ssh pane couldn’t open beside \(title)." }
        // @Published announces before it stores, so the new value is passed along.
        subscription = document.$workspace.dropFirst().sink { [weak self] workspace in
            MainActor.assumeIsolated { self?.refresh(workspace) }
        }
        // A removal in any window redraws this one's rows.
        boardSubscription = removalBoard.objectWillChange.sink { [weak self] _ in
            MainActor.assumeIsolated { self?.objectWillChange.send() }
        }
        if let feed {
            feedSubscriptions = [
                feed.storePublisher.sink { [weak self] store in MainActor.assumeIsolated { self?.take(store) } },
                feed.tunnelOutcomePublisher.sink { [weak self] outcome in
                    MainActor.assumeIsolated { self?.take(outcome) }
                },
                feed.launchErrorPublisher.sink { [weak self] error in MainActor.assumeIsolated { self?.take(launchError: error) } },
                feed.statusPublisher.sink { [weak self] status in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        // Emptied when a connection ends, not whenever this window has yet to hear
                        // of one: a window opened later must not undo what another asked.
                        if self.helper == .connected, status != .connected { self.launchRequested = [] }
                        self.helper = status
                        self.autoStartOnLaunch()
                    }
                },
            ]
        }
        refresh()
        // The first read runs a login shell: off the main actor, and said if it fell back.
        environmentChanged()
    }

    /// A tunnel's refusal shown as the error; its next success clears it, and only it — an error
    /// set since by something else stays.
    private func take(_ outcome: TunnelOutcome) {
        if let error = outcome.error {
            lastError = error
            shownTunnelError = (outcome.alias, error)
        } else if let shown = shownTunnelError, shown.alias == outcome.alias {
            if lastError == shown.message { lastError = nil }
            shownTunnelError = nil
        }
    }

    /// A launch's arm failure shown as the error; the next armed launch clears it, unless an error
    /// said since by something else is showing.
    private func take(launchError error: String?) {
        if let error {
            lastError = error
            shownLaunchError = error
        } else if let shown = shownLaunchError {
            if lastError == shown { lastError = nil }
            shownLaunchError = nil
        }
    }

    /// Settings › Agents added, changed or removed an agent: the next New Task or New Review offers
    /// the agents as they are now. `readyMade` names the ready-made ones among them.
    public func reloadAgents(_ agents: [AgentDefinition], readyMade: Set<String>) {
        if agents != self.agents { self.agents = agents }
        readyMadeAgents = readyMade
        Task { [weak self] in await self?.refreshInstalledAgents() }
    }

    /// What a row's mark is called: a built-in's name, a custom agent's as its definition names it —
    /// its id once the agent is gone — and “Shell”.
    public func agentName(_ agent: SessionAgent) -> String {
        switch agent {
        case .shell: return "Shell"
        case .custom(let id): return agents.first { $0.id == id }?.name ?? id
        default: return AgentPresets.all.first { $0.id == agent.rawValue }?.name ?? agent.rawValue
        }
    }

    /// The host gave up typing a task's first prompt because its agent exited first: said briefly,
    /// as nothing went into what is now the tab's shell.
    public func typedPromptAbandoned(agentId: String, title: String) {
        show(notice: "\(agentName(SessionAgent(agentId: agentId))) exited before its first prompt could be typed in \(title).")
    }

    /// Reads the environment as the launcher now has it — reading it first if it has not been — and
    /// says whether it is a fallback. The app calls it after a Reload or a changed rc file.
    public func environmentChanged() {
        let launcher = self.launcher
        // Weak: a window closed before the login shell answers is not kept alive (nor its rearrange lock).
        environmentRead = Task { [weak self] in
            let source = await BackgroundWork.run { launcher.environment.source }
            self?.environmentWarning = Self.warning(source)
            await self?.refreshInstalledAgents()
        }
    }

    static func warning(_ source: ResolvedEnvironment.Source) -> String? {
        guard case .fallback(let reason) = source else { return nil }
        return "Your login shell’s environment couldn’t be read (\(reason)); Shellforge is using a fallback PATH. Settings › Core shows it."
    }

    public func addProject(folder: String) async {
        let (launcher, snapshot) = (self.launcher, document.workspace)
        working = "Adding \(URL(fileURLWithPath: folder).lastPathComponent)…"
        defer { working = nil }
        let found = await Task.detached { try ProjectFolders.project(at: folder, in: snapshot, launcher: launcher) }.result
        var added: Project?
        attempt {
            let project = try found.get()
            try document.update { workspace in
                // Another window may have added it while git was running.
                guard !workspace.projects.contains(where: { $0.path == project.path }) else {
                    throw ProjectFolders.Refusal.alreadyAdded(project.path)
                }
                workspace.projects.append(project)
            }
            added = project
        }
        // The "Adding…" banner goes before the question does.
        working = nil
        if let added { await offerWorktreeImport(added) }
    }

    /// AiTerm's offer, once a project is added: its existing worktrees as tasks, no agent started.
    func offerWorktreeImport(_ project: Project) async {
        let (launcher, taken) = (self.launcher, document.workspace.tasks.map(\.worktreePath))
        let (found, base) = await BackgroundWork.run {
            ((try? ExistingWorktrees.list(project: project, taken: taken, launcher: launcher)) ?? [],
             Repository.defaultBranch(of: project.path, launcher: launcher))
        }
        guard !found.isEmpty else { return }
        // Two whole sentences, not a suffix: the package's text is English-only for now (README),
        // and a sentence per count is what a later catalog plural replaces.
        // TODO(l10n): a catalog plural replaces this
        let message = found.count == 1 ? "Import 1 worktree?" : "Import \(found.count) worktrees?"
        let answer = await prompter.ask(AlertPrompt(message: message,
                                                    detail: "Adds existing worktrees as tasks without starting agents.",
                                                    buttons: ["Import", "Skip"], escape: 1))
        // Anything can run across the await: the project can have gone, a worktree been deleted, locked
        // as a review or become a task. They are read again, and only those still offered come in.
        guard answer.confirmed, self.project(project.id) != nil else { return }
        let offered = Set(found.map { ExistingWorktrees.resolved($0.path) })
        let now = document.workspace.tasks.map(\.worktreePath)
        let fresh = await BackgroundWork.run { (try? ExistingWorktrees.list(project: project, taken: now, launcher: launcher)) ?? [] }
        guard self.project(project.id) != nil else { return }
        let known = Set(document.workspace.tasks.map { ExistingWorktrees.resolved($0.worktreePath) })
        let tasks = ExistingWorktrees.imported(fresh.filter {
            let path = ExistingWorktrees.resolved($0.path)
            return offered.contains(path) && !known.contains(path)
        }, project: project, baseBranch: base, agent: nil, model: nil, reasoning: nil)
        attempt { try document.update { workspace in tasks.forEach { workspace.addTask($0) } } }
    }

    /// The New Task sheet for `projectId`, the SSH config read first when the project names a host:
    /// the pane it offers is the config's now, not the last refresh's.
    public func prepareNewTask(for projectId: UUID) async -> NewTaskModel? {
        // The sheet looks for each agent's CLI on PATH: read the environment here first, off the
        // main actor, so a New Task opened right after launch runs no login shell on it.
        // The Jira connection too: a Keychain read, which may wait for its prompt.
        let launcher = self.launcher, readJira = jiraSettings
        let jira = await BackgroundWork.run { () -> JiraConfig? in
            _ = launcher.environment
            return readJira()
        }
        if project(projectId)?.sshHost != nil { _ = await loadSSHHosts() }
        return makeNewTaskModel(for: projectId, jira: jira)
    }

    /// The New Task sheet for `projectId`: the agent last started there while its CLI is installed,
    /// else the first installed one; its last model; and the project's branches, read when shown.
    /// `jira` is the saved connection, read off the main actor (`prepareNewTask`).
    public func makeNewTaskModel(for projectId: UUID, jira: JiraConfig?) -> NewTaskModel? {
        guard let project = document.workspace.projects.first(where: { $0.id == projectId }), !agents.isEmpty else { return nil }
        let launcher = self.launcher
        let available = Set(agents.filter { launcher.locate($0.command) != nil }.map(\.id))
        let last = document.workspace.lastAgentByProject[projectId]
        let agentId = last.flatMap { available.contains($0) ? $0 : nil }
            ?? agents.first { available.contains($0.id) }?.id ?? agents[0].id
        var draft = TaskDraft(baseBranch: Repository.fallbackDefaultBranch, agentId: agentId, model: "", reasoning: nil)
        draft.branchFormat = project.branchFormat
        draft.branchPattern = project.branchPattern
        draft.paneHost = paneHost(of: project)
        draft.openSSH = draft.paneHost != nil && document.workspace.lastOpenSSHByProject[projectId] ?? true
        let path = project.path
        return NewTaskModel(project: project, agents: agents, available: available, draft: draft,
                            rememberedModels: document.workspace.lastModelByAgent, modelDefaults: modelDefaults(), catalogue: catalogue,
                            branches: { Repository.branches(of: path, launcher: launcher) },
                            submit: { [weak self] draft in try await self?.newTask(draft: draft, in: projectId) },
                            // Read once, as the sheet opens: a Keychain read is too slow for every keystroke.
                            searchIssues: NewTaskModel.jiraSearcher(for: project, jira: jira),
                            sshHost: paneHost(of: project),
                            existingWorktrees: { [taken = document.workspace.tasks.map(\.worktreePath)] in
                                (try? ExistingWorktrees.list(project: project, taken: taken, launcher: launcher)) ?? []
                            },
                            projectBranch: { (try? ProjectFolderTasks.checkedOutBranch(of: project, launcher: launcher)) ?? "" },
                            home: FileManager.default.homeDirectoryForCurrentUser, runner: tools.runner, quiet: readyMadeAgents)
    }

    /// AiTerm's create: the worktree on the draft's branch, the agent's command (its first prompt
    /// written beside it when too long or too strange to type), then the task saved and its tab
    /// opened running the agent. Throws, with nothing saved, so the sheet keeps its draft and says why.
    public func newTask(draft: TaskDraft, in projectId: UUID) async throws {
        guard let project = document.workspace.projects.first(where: { $0.id == projectId }) else { throw ProjectGone() }
        guard let agent = agents.first(where: { $0.id == draft.agentId }) else { return }
        let launcher = self.launcher, taken = document.workspace.tasks.map(\.worktreePath)
        let secrets = self.secrets, runner = tools.runner
        // The sheet's Cancel and its step line, read here: they do not follow the work to its queue.
        let cancellation = CreationContext.cancellation, report = CreationContext.report
        // A Project folder task on another branch: the folder is switched first, or the task moves to
        // the worktree that has the branch.
        let draft = try await { () async throws -> TaskDraft in
            guard draft.worktree == .projectFolder, let branch = draft.folderBranch else { return draft }
            return try await prepareProjectFolder(draft: draft, branch: branch, project: project, taken: taken)
        }()
        // One Create per existing worktree, in every window, from before anything is written there.
        let reserved = draft.useExisting ? draft.existing.map { ExistingWorktrees.resolved($0.path) } : nil
        if let reserved, let picked = draft.existing {
            guard !removalBoard.adopting.contains(reserved) else { throw ExistingWorktrees.Refusal.taken(picked.branch) }
            removalBoard.adopting.insert(reserved)
        }
        defer { if let reserved { removalBoard.adopting.remove(reserved) } }
        // Held for Remove Project from the start of git's work until the task is saved.
        let made = try await whileCreating(in: projectId) { () async throws -> (TaskItem, AgentLaunch) in
            let made = try await BackgroundWork.run { () throws -> (TaskItem, AgentLaunch) in
                // Looked for again here: the sheet read what was installed when it opened, and a tab
                // whose first line is "command not found" is worse than a refusal.
                guard launcher.locate(agent.command) != nil else { throw AgentNotInstalled(agent: agent.name) }
                // Continued in a worktree that exists, run in the project's own folder, or in one made for it.
                let task: TaskItem, modelRequired = !agent.takesNoModel
                switch draft.worktree {
                case .existing:
                    task = try ExistingWorktrees.adopt(draft: draft, in: project, taken: taken, launcher: launcher, modelRequired: modelRequired)
                case .projectFolder: task = try ProjectFolderTasks.make(draft: draft, in: project, launcher: launcher, modelRequired: modelRequired)
                case .new:
                    task = try TaskWorktrees.create(draft: draft, in: project, launcher: launcher,
                                                    cancellation: cancellation, progress: report, modelRequired: modelRequired)
                }
                let launch: AgentLaunch
                do {
                    // Its secrets are read here, off the main actor: a Keychain read can wait on a prompt.
                    launch = try AgentLaunch.make(agent: agent, model: draft.model, reasoning: draft.reasoning,
                                                  prompt: AgentCommand.composePrompt(userText: draft.promptText, ticket: draft.ticket,
                                                                                     appendTicket: draft.appendTicket),
                                                  worktreePath: task.worktreePath, launcher: launcher, secrets: secrets, runner: runner)
                } catch {
                    // The first prompt could not be written (a symlinked `.shellforge`, say), a secret
                    // isn't in the Keychain, or `shellforge-run` is missing: nothing is saved, and a
                    // worktree this create made goes with it.
                    if draft.worktree == .new {
                        TaskWorktrees.undo(worktree: task.worktreePath, branch: task.branch, project: project, launcher: launcher)
                    }
                    throw error
                }
                // Cancelled after the worktree was made: take back what this create made.
                if cancellation?.isCancelled == true {
                    if draft.worktree == .new {
                        TaskWorktrees.undo(worktree: task.worktreePath, branch: task.branch, project: project, launcher: launcher)
                    }
                    throw CreationCancelled()
                }
                return (task, launch)
            }
            // Or as the work came back here: still nothing is saved.
            if cancellation?.isCancelled == true {
                if draft.worktree == .new {
                    let (path, branch) = (made.0.worktreePath, made.0.branch)
                    await BackgroundWork.run { TaskWorktrees.undo(worktree: path, branch: branch, project: project, launcher: launcher) }
                }
                throw CreationCancelled()
            }
            do {
                try document.update { workspace in
                    // Another window may have made a task of the same worktree while git ran.
                    if draft.useExisting, workspace.tasks.contains(where: {
                        ExistingWorktrees.resolved($0.worktreePath) == ExistingWorktrees.resolved(made.0.worktreePath)
                    }) {
                        throw ExistingWorktrees.Refusal.taken(made.0.branch)
                    }
                    workspace.addTask(made.0)
                    workspace.remember(draft, projectId: projectId)
                    // Only a box the sheet showed is a choice to remember.
                    if draft.paneHost != nil { workspace.lastOpenSSHByProject[projectId] = draft.openSSH }
                    // A task made in a folded project is shown: the project unfolds for it.
                    if let i = workspace.projects.firstIndex(where: { $0.id == projectId }) { workspace.projects[i].collapsed = false }
                }
            } catch {
                // Not saved: no task names the worktree this create made, so it goes, with its branch,
                // or a retry with the same name would be refused over them.
                if draft.worktree == .new {
                    let (path, branch) = (made.0.worktreePath, made.0.branch)
                    await BackgroundWork.run { TaskWorktrees.undo(worktree: path, branch: branch, project: project, launcher: launcher) }
                }
                throw error
            }
            return made
        }
        selectedTaskId = made.0.id
        selectedTerminalId = nil
        // The pane the sheet offered, never one the config grew since it opened.
        let beside = draft.openSSH ? draft.paneHost.map(SSHConfig.paneCommand(alias:)) : nil
        // The line typed is the launch's, exactly as made: quoted there, and never again.
        host.openTab(in: made.0.worktreePath, taskId: made.0.id, projectId: projectId, title: made.0.title, command: made.1.command,
                     environment: openingTaskTab(in: projectId), beside: beside, launch: made.1)
    }

    /// Shows the task: its first open tab, or a new one in its worktree when none is open.
    public func select(task id: UUID) {
        guard let node = tree.projects.lazy.flatMap(\.tasks).first(where: { $0.id == id }) else { return }
        // Assigned only when it changes: an equal assignment still redraws the whole sidebar.
        if selectedTerminalId != nil { selectedTerminalId = nil }
        guard let tab = node.tabs.first else {
            selectedTaskId = id
            // A shell, as AiTerm's New Terminal: the agent ran once, in the task's first tab.
            host.openTab(in: node.task.worktreePath, taskId: id, projectId: node.task.projectId, title: node.task.title, command: nil,
                         environment: openingTaskTab(in: node.task.projectId))
            return
        }
        if tab.id == host.selectedTabId {
            // Nothing will move: picking the task is the only sign it was looked at.
            shown(id, explicit: true)
        } else {
            // Selecting the tab refreshes, and the refresh sees it opened.
            selectedTaskId = id
            host.select(tab: tab.id)
        }
    }

    /// The keyboard's way to a task (Next, Previous, Focus View): its tab in this window when it has
    /// one, else only the selection. Unlike a click it opens nothing: stepping through tasks must not
    /// leave a shell behind for each, nor a second tab for one whose tab is in another window.
    public func show(task id: UUID) {
        guard let node = tree.projects.lazy.flatMap(\.tasks).first(where: { $0.id == id }) else { return }
        if selectedTaskId != id { selectedTaskId = id }
        if selectedTerminalId != nil { selectedTerminalId = nil }
        if let tab = node.tabs.first, tab.id != host.selectedTabId { host.select(tab: tab.id) }
    }

    public func select(tab id: String) {
        host.select(tab: id)
    }

    /// This window's tabs a panel opened for `owner`, in tab order.
    public func panelTabs(for owner: PanelTab) -> [TabSnapshot] {
        tree.panelTabs.filter { $0.panel == owner }
    }

    /// `tabs` is the window's tabs when the caller has just read them: each read walks every pane.
    private func rebuildTree(_ workspace: Workspace, tabs: [TabSnapshot]? = nil) {
        let built = SidebarTree.build(workspace, tabs: tabs ?? host.tabs, isOwned: { self.owns($0, in: workspace) })
        // Announced only when what is drawn differs; a title no row shows is kept quietly.
        if built != tree {
            if !built.drawsTheSame(as: tree, selectedTask: selectedTaskId) { objectWillChange.send() }
            tree = built
        }
        // Here rather than in `refresh`, so a tab moved by a config change (`sshHosts`) keeps no
        // stale footer context either.
        contexts.prune(keeping: Set(tree.projects.flatMap(\.tasks).map { FooterRow.task($0.id) }
                                    + (tree.otherTabs + tree.panelTabs + terminalTabs).map { FooterRow.tab($0.tabId) }))
    }

    /// Whether a panel tab's owner exists: an ssh tab's host in the config (or the config not read
    /// yet), a file tab's project, a diff tab's repository's project or task.
    func owns(_ panel: PanelTab, in workspace: Workspace) -> Bool {
        switch panel {
        case .ssh(let alias):
            return sshHosts.map { $0[alias] != nil } ?? true
        case .file(let project, _):
            return workspace.projects.contains { $0.id == project }
        case .diff(let repo, _):
            // `project:<uuid>` or `task:<uuid>`, as `PanelTab` parsed it.
            let parts = repo.split(separator: ":", maxSplits: 1)
            guard parts.count == 2, let id = UUID(uuidString: String(parts[1])) else { return false }
            switch parts[0] {
            case "project": return workspace.projects.contains { $0.id == id }
            case "task": return workspace.tasks.contains { $0.id == id }
            default: return false
            }
        }
    }

    private func refresh(_ workspace: Workspace? = nil) {
        // Assigned only when it differs: `@Published` announces every assignment, and every
        // announcement redraws the whole sidebar.
        let current = workspace ?? document.workspace
        // Read once for the whole refresh: the real host walks every pane of the window per read.
        let tabs = host.tabs
        let selectedTabId = host.selectedTabId
        rebuildTree(current, tabs: tabs)
        if selectedTabId != drawnTabId { drawnTabId = selectedTabId }
        if current.dividers != drawnDividers { drawnDividers = current.dividers }
        let hasSSHTab = tree.panelTabs.contains { if case .ssh = $0.panel { true } else { false } }
        refreshSSHHosts(tree.projects.map(\.project), hasSSHTab: hasSSHTab)
        detectProviders(tree.projects.map(\.project))
        // A project removed, in this window or another, leaves nothing read about it behind.
        let present = Set(current.projects.map(\.id))
        for gone in Set(providers.keys).union(defaultBranches.keys).subtracting(present) { forgetCaches(of: gone) }
        // Follow iTerm2: whatever tab is selected decides the task shown.
        let opened = selectedTabId != lastSelectedTab
        lastSelectedTab = selectedTabId
        if let selected = tabs.first(where: { $0.id == selectedTabId }) {
            if let task = tree.task(owning: selected) {
                if selectedTerminalId != nil { selectedTerminalId = nil }
                shown(task.id, explicit: opened)
            } else {
                // A tab of no task is shown: no task is — a terminal's, perhaps.
                if selectedTaskId != nil { selectedTaskId = nil }
                if let id = selected.terminalId, document.workspace.terminals.contains(where: { $0.id == id }) {
                    shown(terminal: id, explicit: opened)
                } else if selectedTerminalId != nil {
                    selectedTerminalId = nil
                }
            }
        }
    }

    // -- the footer -----------------------------------------------------------------

    /// Each task's and other tab's last context fill per agent, as AiTerm's `LiveSessions` keeps it:
    /// a tab change or a closed tab leaves the row's fill as it was.
    public private(set) var contexts = SessionContexts()

    /// What the daemon says now: every session's fill remembered against its row first, then
    /// published.
    private func take(_ store: SessionStore) {
        // The same store again (a resend, an event that changed nothing here): nothing to redraw.
        guard store != sessions else { return }
        let old = sessions.sessions
        let row = footerRowResolver(store)
        for session in store.sessions.values { contexts.remember(session, replacing: old[session.sessionId], row: row) }
        // A snapshot only fills what is not known yet, so seeding on every update is safe.
        contexts.seed(from: Array(store.sessions.values), row: row)
        sessions = store
        autoStartOnLaunch()
    }

    /// A session's footer row, read against `store` — the update being taken, so a pane that appears
    /// and reports at once is placed at once: its task while the workspace has it; else the sidebar
    /// tab it is a pane of — the tab's task when the tab opened one (a split carries no tag of its
    /// own), or the tab itself when it is outside any task. One map per update, so each lookup is
    /// a dictionary read.
    private func footerRowResolver(_ store: SessionStore) -> (SessionInfo) -> FooterRow? {
        let tasks = Set(document.workspace.tasks.map(\.id))
        // Terminal and panel tabs keep the footer row they had as other tabs: the tab's own.
        let others = Set((tree.otherTabs + tree.panelTabs + terminalTabs).map(\.tabId))
        var byPane: [String: FooterRow] = [:]
        for tab in host.tabs {
            let row: FooterRow? = tab.taskId.flatMap { tasks.contains($0) ? FooterRow.task($0) : nil }
                ?? (others.contains(tab.tabId) ? .tab(tab.tabId) : nil)
            guard let row else { continue }
            byPane[tab.id] = row
            for pane in store.sessions(ofTab: tab.id) { byPane[pane.sessionId] = row }
        }
        return { session in
            if let task = session.taskUUID, tasks.contains(task) { return .task(task) }
            return byPane[session.sessionId]
        }
    }

    /// What the sidebar draws, in order: each project, and unless it is folded its tasks — the selected
    /// task's tabs under it when it has more than one; then the tabs of no task. With no project, the
    /// empty state comes first. Exactly one row is selected: the current tab when it is listed, else
    /// the task it belongs to (AiTerm's one painter, one row). While rearranging, the order is the
    /// draft's and there are no tabs: no `.tab` rows, no Other tabs.
    public var rows: [SidebarRow] {
        let draft = rearrange
        var rows: [SidebarRow] = tree.projects.isEmpty ? [.empty] : []
        // With no project the empty state stands alone; a rule under it would divide nothing.
        let entries = draft?.entries ?? (tree.projects.isEmpty ? [] : SidebarLayout.entries(projects: tree.projects.map(\.project), dividers: document.workspace.dividers))
        // While rearranging, everything shows: the filter is for finding, not for moving.
        if draft == nil && rowFilter.isActive { return filteredRows() }
        rows += entryRows(entries, draft: draft)
        guard draft == nil else { return rows }
        if !tree.otherTabs.isEmpty {
            let current = host.selectedTabId
            rows.append(.otherTabsHeading)
            rows += tree.otherTabs.map { .tab($0, selected: selectedTaskId == nil && $0.id == current) }
        }
        return rows
    }

    /// The rows while the filter is on: each project it keeps, unfolded, with only the tasks and
    /// terminals it keeps — no tunnels, no dividers — then the other tabs whose title matches.
    private func filteredRows() -> [SidebarRow] {
        let filter = rowFilter
        var rows: [SidebarRow] = []
        for node in tree.projects {
            guard let kept = filter.children(of: node, status: { [self] child in
                switch child {
                case .task(let id): status(ofTask: id)
                case .terminal(let id): status(ofTerminal: id)
                }
            }) else { continue }
            rows.append(.project(node, collapsed: false))
            rows += childRows(of: node, order: kept, listsTabs: true)
        }
        let current = host.selectedTabId
        let others = tree.otherTabs.filter { filter.matches($0.title) && filter.matches(status: status(ofTab: $0.id)) }
        if !others.isEmpty {
            rows.append(.otherTabsHeading)
            rows += others.map { .tab($0, selected: selectedTaskId == nil && $0.id == current) }
        }
        return rows
    }

    /// How many tasks and terminals are in `state`, for the filter's chips.
    public func count(of state: SessionState) -> Int {
        tree.projects.reduce(0) { total, node in
            total + node.tasks.filter { status(ofTask: $0.id) == state }.count
                + node.terminals.filter { status(ofTerminal: $0.id) == state }.count
        }
    }

    /// Every task and terminal, for the filter's All chip.
    public var childCount: Int { tree.projects.reduce(0) { $0 + $1.tasks.count + $1.terminals.count } }

    /// The rows of the projects and dividers in `entries`, in that order: the one builder both the
    /// normal sidebar and rearrange mode draw with. A draft supplies each project's SSH and child
    /// order and turns the tabs off.
    private func entryRows(_ entries: [SidebarEntry], draft: RearrangeDraft?) -> [SidebarRow] {
        var rows: [SidebarRow] = []
        // A hand-edited workspace may repeat a project: the first is drawn, never a crash.
        let nodes = Dictionary(tree.projects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let dividers = Dictionary(document.workspace.dividers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for entry in entries {
            switch entry {
            case .divider(let id):
                if let divider = dividers[id] { rows.append(.divider(DividerRowItem(divider: divider))) }
            case .project(let id):
                guard let node = nodes[id] else { continue }
                rows.append(.project(node, collapsed: node.project.collapsed))
                guard !node.project.collapsed else { continue }
                rows += tunnelRows(of: node.project, in: draft?.tunnels[id]).map(SidebarRow.tunnel)
                rows += childRows(of: node, order: draft?.children[id] ?? node.children, listsTabs: draft == nil)
            }
        }
        return rows
    }

    /// A project's task and terminal rows in `order`; with `listsTabs`, the selected task's tabs under it.
    private func childRows(of node: ProjectNode, order: [ProjectChild], listsTabs: Bool) -> [SidebarRow] {
        let current = host.selectedTabId
        let tasks = Dictionary(node.tasks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let terminals = Dictionary(node.terminals.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var rows: [SidebarRow] = []
        for child in order {
            switch child {
            case .task(let id):
                guard let task = tasks[id] else { continue }
                let showsTabs = listsTabs && task.id == selectedTaskId && task.tabs.count > 1
                let ownsCurrent = task.tabs.contains { $0.id == current }
                rows.append(.task(task, selected: task.id == selectedTaskId && !(showsTabs && ownsCurrent)))
                if showsTabs { rows += task.tabs.map { .tab($0, selected: $0.id == current) } }
            case .terminal(let id):
                guard let terminal = terminals[id] else { continue }
                rows.append(.terminal(terminal, selected: terminal.id == selectedTerminalId))
            }
        }
        return rows
    }

    /// Branch Names: how New Task names this project’s branches from now on.
    public func setBranchFormat(_ format: BranchFormat, of project: UUID) {
        attempt {
            try document.update { workspace in
                if let i = workspace.projects.firstIndex(where: { $0.id == project }) { workspace.projects[i].branchFormat = format }
            }
        }
    }

    /// Branch Names › Custom…, or a suggestion picked: New Task names this project's branches by
    /// `pattern` from now on. A preset's pattern picks that preset.
    public func setBranchPattern(_ pattern: String, of project: UUID) {
        let format: BranchFormat = switch pattern {
        case BranchPattern.typeAndName: .typeAndName
        case BranchPattern.ticketKey: .ticketKey
        default: .custom
        }
        attempt {
            try document.update { workspace in
                guard let i = workspace.projects.firstIndex(where: { $0.id == project }) else { return }
                workspace.projects[i].branchFormat = format
                workspace.projects[i].branchPattern = format == .custom ? pattern : nil
            }
        }
    }

    /// What Branch Names suggests for a project: its repository's convention, while that is not
    /// already how New Task names its branches.
    public func branchSuggestion(for id: UUID) -> BranchConvention? {
        guard let convention = branchConventions[id], let project = project(id),
              convention.pattern != project.effectiveBranchPattern else { return nil }
        return convention
    }

    /// The suggestion's menu item: what it gives a sample task, and where it was read.
    static func branchSuggestionTitle(_ convention: BranchConvention) -> String {
        "Use \(BranchPattern.render(convention.pattern, type: .feat, key: "ABC-123", summary: "Add login page")) (from \(convention.source))"
    }

    /// Folds or unfolds a project, as AiTerm's chevron does; kept with the workspace.
    public func toggleCollapsed(_ project: UUID) {
        attempt {
            try document.update { workspace in
                if let i = workspace.projects.firstIndex(where: { $0.id == project }) { workspace.projects[i].collapsed.toggle() }
            }
        }
        // A folded project's badges were not read while it was folded: read them now, not on a tick.
        if self.project(project)?.collapsed == false { Task { await refreshDiffs() } }
    }

    /// Reads each project's provider it does not know yet, off the main thread.
    /// `projects` is the tree's: `@Published` announces before it stores, so the document's own copy is
    /// the one before the change when a refresh asks.
    private func detectProviders(_ projects: [Project]) {
        // Not one already known or being looked up: iTerm2 refreshes the sidebar many times while
        // it restores its windows, long before git answers.
        let unknown = projects.filter { providers[$0.id] == nil && !detecting.contains($0.id) }
        guard !unknown.isEmpty else { return }
        providerLookups += unknown.count
        detecting.formUnion(unknown.map(\.id))
        let facts = repositoryFacts
        // Weak: a window closed while git answers is not kept alive by the lookup.
        Task { [weak self] in
            let found = await BackgroundWork.run {
                unknown.map { project -> (UUID, Provider, String?, BranchConvention?) in
                    let read = facts.facts(of: project.path)
                    return (project.id, read.provider, read.defaultBranch, read.branchConvention)
                }
            }
            guard let self else { return }
            // One publication for the batch, not one redraw per project.
            var next = providers, branches = defaultBranches, conventions = branchConventions
            // A project removed while git ran is not written back.
            for (id, provider, branch, convention) in found where project(id) != nil {
                next[id] = provider
                if let branch { branches[id] = branch }
                if let convention { conventions[id] = convention }
            }
            providers = next
            defaultBranches = branches
            if conventions != branchConventions { branchConventions = conventions }
            detecting.subtract(found.map(\.0))
        }
    }

    /// A project's provider and, for one whose menu offers Pull, its default branch.
    struct ProjectFacts: Equatable, Sendable { var provider: Provider; var defaultBranch: String?; var branchConvention: BranchConvention? }

    /// One for each launcher — the app has one — so a window opened later reads no git for a
    /// project another window has read.
    private nonisolated static let sharedFacts = Locked<[ObjectIdentifier: RepositoryFacts<ProjectFacts>]>([:])

    nonisolated static func sharedRepositoryFacts(launcher: CommandLauncher) -> RepositoryFacts<ProjectFacts> {
        sharedFacts.withLock { all in
            if let one = all[ObjectIdentifier(launcher)] { return one }
            // It holds the launcher, so the identifier is never another launcher's.
            let made = RepositoryFacts<ProjectFacts> { path in
                let provider = ProviderDetector.provider(ofRepositoryAt: path, launcher: launcher)
                // Only a menu that offers Pull names the branch.
                return ProjectFacts(provider: provider,
                                    defaultBranch: offersPull(provider) ? Repository.defaultBranch(of: path, launcher: launcher) : nil,
                                    branchConvention: BranchConventionDetector.detect(in: path, launcher: launcher))
            }
            all[ObjectIdentifier(launcher)] = made
            return made
        }
    }

    /// What the sidebar read about a project it no longer has.
    func forgetCaches(of id: UUID) {
        if providers[id] != nil { providers[id] = nil }
        if defaultBranches[id] != nil { defaultBranches[id] = nil }
        if branchConventions[id] != nil { branchConventions[id] = nil }
        detecting.remove(id)
        if shownPullError?.project == id { shownPullError = nil }
    }

    public func status(ofTask id: UUID) -> SessionState { sessions.status(ofTask: id) }
    public func status(ofTab id: String) -> SessionState { sessions.status(ofTab: id) }
    /// Whether the task's or tab's dot is guessed from the terminal, for its tooltip.
    public func statusIsGuessed(ofTask id: UUID) -> Bool { TaskStatus.isGuessed(sessions.sessions(ofTask: id)) }
    public func statusIsGuessed(ofTab id: String) -> Bool { TaskStatus.isGuessed(sessions.sessions(ofTab: id)) }
    /// When the task's agents last reported exactly, for the age at the end of its row; nil while none has.
    public func lastReport(ofTask id: UUID) -> Date? { ActivityAge.lastReport(sessions.sessions(ofTask: id)) }

    /// Every terminal row's tabs in this window.
    var terminalTabs: [TabSnapshot] { tree.projects.flatMap(\.terminals).flatMap(\.tabs) }

    /// A terminal row is the one selected: no task is (Terminals/).
    func selectTerminalRow(_ id: UUID?) {
        if selectedTerminalId != id { selectedTerminalId = id }
        if id != nil, selectedTaskId != nil { selectedTaskId = nil }
    }

    /// The task the user is now looking at. A done one has been seen — when the user picked it or
    /// opened one of its tabs (`explicit`), or the selection moved to it; not on every refresh while
    /// it stays selected.
    private func shown(_ id: UUID, explicit: Bool) {
        let changed = selectedTaskId != id
        if changed { selectedTaskId = id }
        // Any done tab, even beside one still working: the daemon marks only the done ones seen.
        if explicit || changed, sessions.sessions(ofTask: id).contains(where: { $0.state == .done }) { feed?.markSeen(task: id) }
    }

    func attempt(_ action: () throws -> Void) {
        do {
            try action()
            lastError = nil
        } catch let refusal as ProjectFolders.Refusal {
            switch refusal {
            case .notARepository(let reason): lastError = reason
            case .alreadyAdded(let path): lastError = "\(path) is already in the sidebar."
            }
        } catch {
            lastError = String(describing: error)
        }
    }
}
