import Combine
import Foundation
import ShellforgeCore

/// One project's part of the Files panel.
public struct FilesSection: Equatable, Identifiable {
    public var project: Project
    public var state: State
    /// Why the last file opened in this project opened nothing, in plain words: shown until the
    /// next file is opened.
    public var problem: String?
    public var id: UUID { project.id }

    public enum State: Equatable, Sendable {
        case loading
        case tree([FileNode])
        case missing
        case unreadable(String)
    }
}

/// The Files panel's trees, one per workspace project. Each project's folder is watched; a change
/// there lists that project again, off the main actor, unless git ignores where it happened. While
/// no window shows the panel a change only marks its project, which is listed when one shows it
/// again. Which folders are open is remembered per project, on this Mac. The app has one, which
/// every window's panel draws.
@MainActor
public final class FilesModel: ObservableObject {
    @Published public private(set) var sections: [FilesSection] = []

    /// Per project (its UUID string): the open folders' relative paths. "" is the project's own
    /// section, and is stored when it is CLOSED, since sections are open by default.
    static let expandedKey = "NoSyncShellforgeFilesExpanded"

    private let launcher: CommandLauncher
    private let defaults: UserDefaults
    /// `expandedKey`'s value, read once: the app has one model, so nothing else writes it.
    private var stored: [String: [String]]
    private let makeWatcher: (String) -> FolderWatching
    private let list: @Sendable (String, CommandLauncher) -> ProjectFiles.Listing
    private let readIgnored: @Sendable (String, CommandLauncher) -> IgnoredPaths
    private let pool: ReadPool
    private var watchers: [UUID: FolderWatching] = [:]
    /// A project's epoch changes when it is added, removed or its folder changes; a listing that
    /// started in an earlier epoch is dropped, so it cannot land on a section it was not for.
    private var epochs: [UUID: Int] = [:]
    /// The newest refresh whose listing is showing, per project: one started earlier that finishes
    /// later is dropped, so the newest listing wins and none is lost to an overlap.
    private var applied: [UUID: Int] = [:]
    private var counter = 0
    /// A project's running refresh loop, and whether an event came while it ran (one more
    /// refresh follows, however many events there were).
    private var loops: [UUID: Task<Void, Never>] = [:]
    private var dirty: Set<UUID> = []
    private var loopTokens: [UUID: Int] = [:]
    /// Whether a window shows the panel; while none does, `stale` collects what changed.
    public private(set) var isShown = true
    /// Projects that changed while no window showed the panel: listed when one shows it.
    private var stale: Set<UUID> = []
    /// What each project's repository ignores, as last listed; a change only there is dropped.
    private var ignored: [UUID: IgnoredPaths] = [:]
    /// Projects whose ignore rules changed, or were never read: their next listing reads them.
    private var rulesChanged: Set<UUID> = []
    /// When each project's ignored paths were last listed again for a change outside them.
    private var relearnt: [UUID: Date] = [:]
    private let now: @Sendable () -> Date
    /// The pruning of `stored` the first workspace starts. For tests.
    private(set) var pruning: Task<Void, Never>?
    /// Events handed from the watcher's queue to the main actor, so tests can await them.
    private let hops = EventHops()

    /// `list` and `ignored` are for tests that must see where listing runs or what is ignored; they
    /// default to `ProjectFiles.list` and `IgnoredPaths.read`. `pool` is where listings wait their turn.
    public init(projects: [Project], launcher: CommandLauncher, defaults: UserDefaults,
                watcher: @escaping (String) -> FolderWatching,
                list: @escaping @Sendable (String, CommandLauncher) -> ProjectFiles.Listing = { ProjectFiles.list($0, launcher: $1) },
                ignored: @escaping @Sendable (String, CommandLauncher) -> IgnoredPaths = { IgnoredPaths.read($0, launcher: $1) },
                pool: ReadPool = .panels, now: @escaping @Sendable () -> Date = Date.init) {
        self.launcher = launcher
        self.defaults = defaults
        self.stored = defaults.dictionary(forKey: Self.expandedKey) as? [String: [String]] ?? [:]
        self.makeWatcher = watcher
        self.list = list
        self.readIgnored = ignored
        self.pool = pool
        self.now = now
        update(projects: projects)
    }

    // -- projects -------------------------------------------------------------------------

    private var following: AnyCancellable?

    /// Follows the workspace's projects, delivered on the main thread: added, removed or reordered
    /// in Sessions, the sections follow in the workspace's order.
    public func follow(_ projects: some Publisher<[Project], Never>) {
        following = projects.removeDuplicates().sink { [weak self] projects in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.update(projects: projects)
                // The first workspace is the one loaded: what is stored for projects or folders
                // gone since is dropped then.
                if self.pruning == nil { self.pruning = Task { await self.prune(keeping: projects) } }
            }
        }
    }

    public func update(projects: [Project]) {
        let ids = Set(projects.map(\.id))
        for id in Array(watchers.keys) where !ids.contains(id) { forget(id) }
        let existing = Dictionary(sections.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var started: [UUID] = []
        sections = projects.map { project in
            if var section = existing[project.id] {
                guard section.project.path != project.path else {
                    section.project = project
                    return section
                }
                forget(project.id)   // its folder moved: another tree, another watcher
            }
            started.append(project.id)
            return FilesSection(project: project, state: .loading)
        }
        for project in projects where started.contains(project.id) {
            counter += 1
            epochs[project.id] = counter
            let watcher = makeWatcher(project.path)
            watchers[project.id] = watcher
            let id = project.id
            rulesChanged.insert(id)
            watcher.watch(project.path, onChanges: { [weak self, hops] changes in
                hops.hop { self?.fileEvent(project: id, changes: changes) }
            })
            if isShown { startLoop(project: id) } else { watcher.pause(); stale.insert(id) }
        }
    }

    /// Whether a window shows the panel. Hidden, the watchers pause: no change wakes the app.
    /// Shown again, they tell what changed meanwhile, and those projects are listed again.
    public func setShown(_ shown: Bool) {
        guard shown != isShown else { return }
        isShown = shown
        for watcher in watchers.values { shown ? watcher.resume() : watcher.pause() }
        guard shown else {
            // A listing promised after the running one waits for the panel too.
            stale.formUnion(dirty)
            dirty.removeAll()
            return
        }
        let changed = projectsInOrder(stale)
        stale.removeAll()
        for project in changed { refreshSoon(project: project) }
    }

    /// `ids` in the sections' order, so the first project is listed first.
    private func projectsInOrder(_ ids: Set<UUID>) -> [UUID] {
        sections.map(\.id).filter(ids.contains)
    }

    private func forget(_ id: UUID) {
        watchers.removeValue(forKey: id)?.stop()
        epochs[id] = nil
        applied[id] = nil
        dirty.remove(id)
        stale.remove(id)
        ignored[id] = nil
        rulesChanged.remove(id)
        relearnt[id] = nil
        loops.removeValue(forKey: id)?.cancel()
        loopTokens[id] = nil
    }

    // -- open folders ---------------------------------------------------------------------

    public func isOpen(project: UUID, folder: String) -> Bool {
        let stored = expanded(project).contains(folder)
        return folder.isEmpty ? !stored : stored
    }

    public func toggle(project: UUID, folder: String) {
        var paths = stored[project.uuidString] ?? []
        if let index = paths.firstIndex(of: folder) { paths.remove(at: index) } else { paths.append(folder) }
        objectWillChange.send()
        stored[project.uuidString] = paths.isEmpty ? nil : paths
        defaults.set(stored, forKey: Self.expandedKey)
    }

    private func expanded(_ project: UUID) -> [String] { stored[project.uuidString] ?? [] }

    /// Drops what is stored for projects not in `projects` and for open folders that are no longer
    /// there, checked off the main actor. A project whose own folder is missing keeps its entries:
    /// its disk may only be unplugged. No project at all forgets none: a workspace that could not
    /// be read is empty too. A project added again while the check ran keeps its entry.
    func prune(keeping projects: [Project]) async {
        let snapshot = stored
        let paths = Dictionary(projects.map { ($0.id.uuidString, $0.path) }, uniquingKeysWith: { first, _ in first })
        let drop = await BackgroundWork.run(on: .global(qos: .utility)) { () -> [String: Set<String>?] in
            var drop: [String: Set<String>?] = [:]
            for (key, folders) in snapshot {
                guard let root = paths[key] else {
                    drop[key] = .some(nil)   // the whole entry: the project is gone
                    continue
                }
                guard Self.isFolder(root) else { continue }
                let gone = Set(folders.filter { !$0.isEmpty && !Self.isFolder(root + "/" + $0) })
                if !gone.isEmpty { drop[key] = gone }
            }
            return drop
        }
        guard !drop.isEmpty else { return }
        var pruned = stored
        for (key, folders) in drop {
            guard let current = pruned[key] else { continue }
            if let folders {
                let kept = current.filter { !folders.contains($0) }
                pruned[key] = kept.isEmpty ? nil : kept
            } else if !projects.isEmpty, sections.allSatisfy({ $0.id.uuidString != key }) {
                pruned[key] = nil
            }
        }
        guard pruned != stored else { return }
        objectWillChange.send()
        stored = pruned
        defaults.set(stored, forKey: Self.expandedKey)
    }

    private nonisolated static func isFolder(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    // -- problems -------------------------------------------------------------------------

    /// Shows `problem` (nil clears it) on the project's section.
    public func report(_ problem: String?, project: UUID) {
        guard let index = sections.firstIndex(where: { $0.id == project }), sections[index].problem != problem else { return }
        sections[index].problem = problem
    }

    // -- listing --------------------------------------------------------------------------

    /// Lists the project again; when it returns the section shows the newest listing started. A
    /// listing that changes nothing is not published, so no window draws the panel again for it.
    public func refresh(project: UUID) async {
        guard let epoch = epochs[project], let section = sections.first(where: { $0.id == project }) else { return }
        let path = section.project.path, shown = section.state
        counter += 1
        let generation = counter
        let openFolders = expanded(project).filter { !$0.isEmpty }
        let list = self.list, launcher = self.launcher, readIgnored = self.readIgnored
        // Read with the listing, when the rules changed: a `.gitignore` edit lists again anyway.
        let readsRules = rulesChanged.remove(project) != nil
        let (state, plainFolder, rules) = await pool.run(.project) { () -> (FilesSection.State?, Bool, IgnoredPaths?) in
            let rules = readsRules ? readIgnored(path, launcher) : nil
            let listing = list(path, launcher)
            let state = Self.state(for: listing, path: path, openFolders: openFolders)
            let plainFolder: Bool
            if case .folder = listing { plainFolder = true } else { plainFolder = false }
            return (state == shown ? nil : state, plainFolder, rules)
        }
        if let rules, epochs[project] == epoch { ignored[project] = rules }
        guard !Task.isCancelled, epochs[project] == epoch, generation > applied[project, default: 0],
              let index = sections.firstIndex(where: { $0.id == project }) else { return }
        applied[project] = generation
        if let state { sections[index].state = state }
        // A plain folder's folder opened while this listing ran was not read with it, and may have
        // lost what its own load put in: one more refresh reads it. A repository's tree is whole.
        if plainFolder, expanded(project).contains(where: { !$0.isEmpty && !openFolders.contains($0) }) { refreshSoon(project: project) }
    }

    /// Fills in a folder of a project that is not in a repository, which is listed one level at a
    /// time, and its subfolders still stored open. Nothing to do for a folder that is already
    /// loaded, or in a repository.
    public func loadChildren(project: UUID, folder: String) async {
        guard let epoch = epochs[project], let section = sections.first(where: { $0.id == project }),
              case .tree(let nodes) = section.state, Self.node(at: folder, in: nodes)?.children == nil else { return }
        let path = section.project.path
        let openFolders = expanded(project)
        let children = await BackgroundWork.run { () -> [FileNode] in
            var tree = nodes
            Self.set(ProjectFiles.children(of: folder, in: path), at: folder, in: &tree)
            Self.fill(&tree, openFolders: openFolders, under: folder, path: path)
            return Self.node(at: folder, in: tree)?.children ?? []
        }
        guard !Task.isCancelled, epochs[project] == epoch, let index = sections.firstIndex(where: { $0.id == project }),
              case .tree(var current) = sections[index].state, Self.node(at: folder, in: current)?.children == nil else { return }
        Self.set(children, at: folder, in: &current)
        sections[index].state = .tree(current)
    }

    /// Waits until every event the watchers have reported has been taken in. For tests.
    func eventsDelivered() async {
        await hops.delivered()
    }

    /// The events handed to the main actor that have not run yet. For tests.
    var pendingHops: Int { hops.count }

    /// Waits until the events reported so far have been taken in and their refreshes are done.
    /// For tests.
    func settled() async {
        await eventsDelivered()
        for loop in Array(loops.values) { await loop.value }
    }

    /// A change the watcher reported: dropped when git ignores everywhere it happened; noted for
    /// later while no window shows the panel; else the project is listed again.
    private func fileEvent(project: UUID, changes: [String]) {
        guard watchers[project] != nil else { return }   // a late event for a project that is gone
        let rules = ignored[project]
        if changes.contains(where: (rules ?? .none).changesRules) {
            rulesChanged.insert(project)
        } else if let rules {
            guard let kept = rules.relevant(changes) else { return }
            relearn(project, after: kept)
        }
        guard isShown else {
            stale.insert(project)
            return
        }
        refreshSoon(project: project)
    }

    /// A change outside what is ignored may be a folder that appeared since the list was read (a
    /// first build's output): the listing it causes reads the list again too, at most every
    /// `relearnSpacing` seconds per project. Git's own folder is never listed, so it never asks.
    private func relearn(_ project: UUID, after kept: [String]) {
        guard kept.isEmpty || kept.contains(where: { !IgnoredPaths.isGitFolder($0) }) else { return }
        let time = now()
        if let last = relearnt[project], time.timeIntervalSince(last) < Self.relearnSpacing { return }
        relearnt[project] = time
        rulesChanged.insert(project)
    }

    /// The least time between two listings of a project's ignored paths for changes outside them.
    static let relearnSpacing: TimeInterval = 30

    /// One more refresh after the running one, or one now.
    private func refreshSoon(project: UUID) {
        if loops[project] != nil { dirty.insert(project) } else { startLoop(project: project) }
    }

    /// Refreshes, and again once more if events came meanwhile.
    private func startLoop(project: UUID) {
        counter += 1
        let token = counter
        loopTokens[project] = token
        loops[project] = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                await self.refresh(project: project)
                guard !Task.isCancelled, self.dirty.remove(project) != nil else { break }
            }
            // Only the loop still registered for the project clears it: a project removed and
            // added again has a loop of its own by now.
            if let self, self.loopTokens[project] == token {
                self.loops[project] = nil
                self.loopTokens[project] = nil
            }
        }
    }

    // -- building -------------------------------------------------------------------------

    private nonisolated static func state(for listing: ProjectFiles.Listing, path: String, openFolders: [String]) -> FilesSection.State {
        switch listing {
        case .git(let paths, let submodules):
            return .tree(FileTree.build(paths, submodules: submodules))
        case .folder(var nodes):
            // A refresh must not close what was open.
            fill(&nodes, openFolders: openFolders, under: nil, path: path)
            return .tree(nodes)
        case .missing:
            return .missing
        case .unreadable(let reason):
            return .unreadable(reason)
        }
    }

    /// Reads the open folders of a folder that is not in a repository, shallowest first: every
    /// one when `folder` is nil, else those inside `folder`. One whose parent is not loaded stays
    /// unloaded, and is read when its parent is opened.
    nonisolated static func fill(_ nodes: inout [FileNode], openFolders: [String], under folder: String?, path: String) {
        let inside = openFolders.filter { open in
            guard !open.isEmpty else { return false }
            guard let folder else { return true }
            return open.hasPrefix(folder + "/")
        }
        for open in inside.sorted(by: { $0.split(separator: "/").count < $1.split(separator: "/").count }) {
            guard node(at: open, in: nodes)?.isFolder == true else { continue }
            set(ProjectFiles.children(of: open, in: path), at: open, in: &nodes)
        }
    }

    private nonisolated static func node(at path: String, in nodes: [FileNode]) -> FileNode? {
        guard let first = path.split(separator: "/").first.map(String.init) else { return nil }
        guard let match = nodes.first(where: { $0.name == first }) else { return nil }
        let rest = path.split(separator: "/").dropFirst().joined(separator: "/")
        return rest.isEmpty ? match : node(at: rest, in: match.children ?? [])
    }

    private nonisolated static func set(_ children: [FileNode], at path: String, in nodes: inout [FileNode]) {
        let parts = path.split(separator: "/").map(String.init)
        guard let first = parts.first, let index = nodes.firstIndex(where: { $0.name == first }) else { return }
        if parts.count == 1 {
            nodes[index].children = children
        } else if var inner = nodes[index].children {
            set(children, at: parts.dropFirst().joined(separator: "/"), in: &inner)
            nodes[index].children = inner
        }
    }
}
