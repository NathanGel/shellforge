import Foundation

/// What a repository ignores, as git listed it once: its ignored folders (`node_modules`, `.build`,
/// `dist`) and ignored files. A change under one of them cannot change what the Files or Git panel
/// shows, so a build that writes thousands of files there runs no git. Listed again when an ignore
/// rule or the index changes (`changesRules`), and now and then when a change falls outside the
/// list, so a folder that appears after it was read (a first build) is learnt.
public struct IgnoredPaths: Equatable, Sendable {
    /// Paths relative to the repository's folder, folders without their trailing "/". Each folder
    /// is one git says is ignored itself, and git never shows a file under an ignored folder, a
    /// `!` rule for it included: everything under one is covered.
    public private(set) var entries: Set<String>

    public init(_ entries: Set<String> = []) {
        self.entries = entries
    }

    /// Nothing ignored: a folder that is not a repository, or a listing that failed.
    public static let none = IgnoredPaths()

    /// git's list for the repository at `path`: `--directory` names an ignored folder once rather
    /// than every file in it. It also names a folder that is not ignored but holds only ignored
    /// files (`logs/` for `logs/a.log` under `*.log`), so each folder is asked of `check-ignore`
    /// and kept only when git says the folder itself is ignored: with `dist/*` and `!dist/keep`,
    /// `dist/` is listed while `dist/keep` can still appear and be shown, and `dist` itself is not
    /// ignored. The reads are automatic ones, so the repository's fsmonitor and hooks run nothing.
    /// Nothing when git fails.
    public static func read(_ path: String, launcher: CommandLauncher) -> IgnoredPaths {
        let args = ["ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z"]
        guard let listed = git(args, in: path, launcher: launcher) else { return .none }
        let all = listed.split(separator: "\0").map(String.init)
        var entries = Set(all.filter { !$0.hasSuffix("/") })
        let folders = all.filter { $0.hasSuffix("/") }
        if !folders.isEmpty {
            guard let ignored = ignoredFolders(folders, in: path, launcher: launcher) else { return .none }
            entries.formUnion(ignored)
        }
        return IgnoredPaths(entries)
    }

    /// Of `folders` (each with its trailing "/"), those git ignores themselves, without the "/".
    /// nil when git fails. They go to `check-ignore` as arguments, behind `./` so none is read as
    /// pathspec magic and without the "/", in batches well under the argument limit; it echoes each
    /// ignored one as it was given, and exits 1 when none is. A name git would quote in its answer (a control
    /// character, `"` or a backslash) is left out, so it counts as not ignored: the safe way, as its
    /// changes then still refresh the panels.
    private static func ignoredFolders(_ folders: [String], in path: String, launcher: CommandLauncher) -> Set<String>? {
        let askable = folders.filter { folder in
            !folder.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F || $0 == "\"" || $0 == "\\" }
        }
        var ignored: Set<String> = []
        var batch: [String] = [], bytes = 0
        func ask() -> Bool {
            defer { batch = []; bytes = 0 }
            guard !batch.isEmpty else { return true }
            let args = ["-c", "core.quotePath=false", "check-ignore", "--"] + batch
            guard let out = try? launcher.run("git", AutomaticGitRead.arguments(args, in: path), extra: ["LC_ALL": "C"], timeout: 30),
                  out.status == 0 || out.status == 1, !out.timedOut else { return false }
            for line in out.stdout.split(separator: "\n") where line.hasPrefix("./") {
                ignored.insert(String(line.dropFirst(2)))
            }
            return true
        }
        for folder in askable {
            // Without its "/": `dist/*` matches `dist/` (the `*` empty) but not the folder `dist`.
            // git still sees a folder there, so `build/` matches.
            let argument = "./" + folder.dropLast()
            if bytes + argument.utf8.count > Self.argumentBudget, !ask() { return nil }
            batch.append(argument)
            bytes += argument.utf8.count + 1
        }
        return ask() ? ignored : nil
    }

    /// The bytes of folder names one `check-ignore` takes: far under macOS's 1 MiB `ARG_MAX`,
    /// which the environment shares.
    static let argumentBudget = 128 * 1024

    private static func git(_ args: [String], in path: String, launcher: CommandLauncher) -> String? {
        guard let out = try? launcher.run("git", AutomaticGitRead.arguments(args, in: path), extra: ["LC_ALL": "C"], timeout: 30),
              out.status == 0, !out.timedOut else { return nil }
        return out.stdout
    }

    /// Whether `relative` is an ignored path or lies under an ignored folder.
    public func covers(_ relative: String) -> Bool {
        guard !entries.isEmpty, !relative.isEmpty else { return false }
        var prefix = ""
        for part in relative.split(separator: "/") {
            prefix = prefix.isEmpty ? String(part) : prefix + "/" + part
            if entries.contains(prefix) { return true }
        }
        return false
    }

    /// What of a watcher's batch counts: nil when every change is ignored. An empty batch (the
    /// stream could not say what changed) counts as it is.
    public func relevant(_ changes: [String]) -> [String]? {
        guard !changes.isEmpty else { return changes }
        let kept = changes.filter { !covers($0) }
        return kept.isEmpty ? nil : kept
    }

    /// Whether a change at `relative` can change what is ignored: a `.gitignore` git reads (not one
    /// inside an ignored folder, which tools such as a venv or a test cache write and git never
    /// reads), the repository's own `.git/info/exclude`, or its index (a file added with
    /// `git add -f` inside an ignored folder is tracked, and listed no more).
    public func changesRules(_ relative: String) -> Bool {
        if relative == ".git/info/exclude" || relative == ".git/index" { return true }
        guard relative == ".gitignore" || relative.hasSuffix("/.gitignore") else { return false }
        return !covers((relative as NSString).deletingLastPathComponent)
    }

    /// Whether `relative` is the repository's own git folder or in it: never listed, never ignored.
    public static func isGitFolder(_ relative: String) -> Bool {
        relative == ".git" || relative.hasPrefix(".git/")
    }
}
