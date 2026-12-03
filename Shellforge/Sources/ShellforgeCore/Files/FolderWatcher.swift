import CoreServices
import Foundation

/// Tells when something under a folder changes. A protocol so tests fire the change themselves.
public protocol FolderWatching: AnyObject, Sendable {
    /// Calls `onChange`, on a queue of the watcher's own, when something under `path` that can
    /// change what the panel lists changes. It must not call `stop()` itself.
    func watch(_ path: String, onChange: @escaping @Sendable () -> Void)
    /// The same, with what changed: the relevant paths, relative to `path` ("" for the folder
    /// itself). An empty list says something changed but not what.
    func watch(_ path: String, onChanges: @escaping @Sendable ([String]) -> Void)
    func stop()
    /// Stops telling changes for now, without forgetting what is watched: nothing shows them.
    func pause()
    /// Tells what changed while paused, then each change as before.
    func resume()
}

extension FolderWatching {
    public func pause() {}
    public func resume() {}

    public func watch(_ path: String, onChanges: @escaping @Sendable ([String]) -> Void) {
        watch(path, onChange: { onChanges([]) })
    }
}

/// An FSEvents stream over one folder. The stream coalesces bursts itself (0.3 s) and reports
/// individual files, so a save inside a nested folder counts.
public final class FolderWatcher: FolderWatching, @unchecked Sendable {
    private let queue = DispatchQueue(label: "shellforge.folder-watcher")
    private let onQueue = DispatchSpecificKey<Void>()
    private let lock = NSLock()
    private var stream: FSEventStreamRef?
    private var box: Box?
    /// The folder as `watch` was given it, for `resume()`.
    private var watched: String?
    /// The running stream's start, in the system's event numbering.
    private var startedAt: FSEventStreamEventId = 0
    /// Where a paused stream left off; nil while running or stopped.
    private var resumeFrom: FSEventStreamEventId?
    private let filter: @Sendable (String, String) -> Bool

    private final class Box {
        let root: String
        let filter: @Sendable (String, String) -> Bool
        let onChanges: @Sendable ([String]) -> Void
        init(root: String, filter: @escaping @Sendable (String, String) -> Bool, onChanges: @escaping @Sendable ([String]) -> Void) {
            self.root = root
            self.filter = filter
            self.onChanges = onChanges
        }
    }

    /// `filter` says whether a changed path (as the stream reports it) under the watched folder
    /// counts: the Files panel's by default, `GitWatchPaths.isRelevant` for the Git panel.
    public init(filter: @escaping @Sendable (_ path: String, _ root: String) -> Bool = FolderWatcher.isRelevant) {
        self.filter = filter
        queue.setSpecific(key: onQueue, value: ())
    }

    deinit { stop() }

    /// Whether a change at `path` can change what the panel lists. Git's own folder is noise (its
    /// objects, logs and lock files change all the time) except the three files that decide what
    /// is tracked and what is ignored; task worktrees are not listed. `root` is the watched
    /// folder as the stream reports it (symlinks resolved).
    public static func isRelevant(_ path: String, root: String) -> Bool {
        let base = root.hasSuffix("/") ? String(root.dropLast()) : root
        guard path == base || path.hasPrefix(base + "/") else { return true }
        let parts = path.dropFirst(base.count).split(separator: "/").map(String.init)
        if parts.contains(".git") {
            return parts == [".git", "index"] || parts == [".git", "HEAD"] || parts == [".git", "info", "exclude"]
        }
        return parts.first != ".worktrees"
    }

    /// `path` as the stream reports paths under it: realpath's answer. Foundation's resolving
    /// drops `/private` (`/tmp/x` stays `/tmp/x`) while the stream says `/private/tmp/x/...`.
    static func resolvedRoot(_ path: String) -> String {
        guard let pointer = realpath(path, nil) else { return path }
        defer { free(pointer) }
        return String(cString: pointer)
    }

    /// What a batch of the stream's paths reports: nil when none of them counts, else the ones
    /// that count, relative to `root` — or none at all when one of them is not under `root`.
    static func changes(_ paths: [String], root: String, filter: (String, String) -> Bool) -> [String]? {
        guard !paths.isEmpty else { return [] }
        let relevant = paths.filter { filter($0, root) }
        guard !relevant.isEmpty else { return nil }
        let base = root.hasSuffix("/") ? String(root.dropLast()) : root
        var relative: [String] = []
        for path in relevant {
            if path == base {
                relative.append("")
            } else if path.hasPrefix(base + "/") {
                relative.append(String(path.dropFirst(base.count + 1)))
            } else {
                return []
            }
        }
        return relative
    }

    public func watch(_ path: String, onChange: @escaping @Sendable () -> Void) {
        watch(path, onChanges: { _ in onChange() })
    }

    public func watch(_ path: String, onChanges: @escaping @Sendable ([String]) -> Void) {
        stop()
        let box = Box(root: Self.resolvedRoot(path), filter: filter, onChanges: onChanges)
        lock.withLock {
            self.box = box
            self.watched = path
        }
        start(path, box: box, since: FSEventStreamEventId(kFSEventStreamEventIdSinceNow))
    }

    /// Ends the stream and remembers where it was: `resume()` starts another from there, so what
    /// changed meanwhile is told then, from the system's event history, rather than each change as
    /// it happens. Nothing while not watching or already paused.
    public func pause() {
        let taken: FSEventStreamRef? = lock.withLock {
            guard let stream else { return nil }
            let latest = FSEventStreamGetLatestEventId(stream)
            // A stream that has told nothing yet still says "since now": from when it started.
            resumeFrom = latest == FSEventStreamEventId(kFSEventStreamEventIdSinceNow) ? startedAt : latest
            self.stream = nil
            return stream
        }
        if let taken { end(taken) }
    }

    /// Watches again from where `pause()` left off. Nothing unless paused.
    public func resume() {
        let resumed: (path: String, box: Box, since: FSEventStreamEventId)? = lock.withLock {
            guard stream == nil, let since = resumeFrom, let watched, let box else { return nil }
            resumeFrom = nil
            return (watched, box, since)
        }
        if let resumed { start(resumed.path, box: resumed.box, since: resumed.since) }
    }

    /// What the stream never needs to see: git's objects and logs, which churn on every commit
    /// and fetch, and task worktrees, which have watchers of their own. Every filter drops them;
    /// excluded, the system doesn't wake the app for them. As given and as resolved, since the
    /// stream may match either.
    static func exclusions(for path: String, root: String) -> [String] {
        let names = [".git/objects", ".git/logs", ".worktrees"]
        let bases = path == root ? [path] : [path, root]
        return bases.flatMap { base in names.map { (base as NSString).appendingPathComponent($0) } }
    }

    private func start(_ path: String, box: Box, since: FSEventStreamEventId) {
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(box).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, eventPaths, eventFlags, _ in
            guard let info else { return }
            let box = Unmanaged<Box>.fromOpaque(info).takeUnretainedValue()
            let all = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue() as? [String] ?? []
            // A resumed stream ends its replay with a marker that is no change.
            let historyDone = FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone)
            let paths = all.indices.filter { $0 >= count || eventFlags[$0] & historyDone == 0 }.map { all[$0] }
            guard !paths.isEmpty || all.isEmpty else { return }
            if let changes = FolderWatcher.changes(paths, root: box.root, filter: box.filter) { box.onChanges(changes) }
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes)
        let startedAt = FSEventsGetCurrentEventId()
        guard let stream = FSEventStreamCreate(nil, callback, &context, [path] as CFArray, since, 0.3, flags) else {
            ErrorLogging.record("files", "Watching \(path) failed: the file event stream could not be created")
            return
        }
        FSEventStreamSetExclusionPaths(stream, Self.exclusions(for: path, root: box.root) as CFArray)
        lock.withLock {
            self.stream = stream
            self.startedAt = startedAt
        }
        FSEventStreamSetDispatchQueue(stream, queue)
        if !FSEventStreamStart(stream) {
            ErrorLogging.record("files", "Watching \(path) failed: the file event stream did not start")
        }
    }

    public func stop() {
        let taken: FSEventStreamRef? = lock.withLock {
            defer { stream = nil; resumeFrom = nil }
            return stream
        }
        if let taken { end(taken) }
        lock.withLock { box = nil; watched = nil }
    }

    /// Ends `stream`. A callback already running finishes before its box can go (not from the
    /// queue itself).
    private func end(_ stream: FSEventStreamRef) {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        if DispatchQueue.getSpecific(key: onQueue) == nil { queue.sync {} }
    }
}
