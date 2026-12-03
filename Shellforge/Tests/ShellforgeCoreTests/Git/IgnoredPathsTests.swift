import Foundation
import Testing
@testable import ShellforgeTestSupport
@testable import ShellforgeCore

/// What a repository ignores, as the panels' watchers drop changes by it.
@Suite struct IgnoredPathsTests {
    @Test func aChangeUnderAnIgnoredFolderIsCovered() {
        let rules = IgnoredPaths(["build", "node_modules", "packages/web/dist", ".DS_Store"])
        #expect(rules.covers("build"))
        #expect(rules.covers("build/out/app.o"))
        #expect(rules.covers("packages/web/dist/main.js"))
        #expect(rules.covers(".DS_Store"))
        #expect(!rules.covers("builder/app.ts"), "a name that only starts like one")
        #expect(!rules.covers("packages/web/src/main.ts"))
        #expect(!rules.covers(""), "the folder itself")
        #expect(!rules.covers(".git/index"))
    }

    @Test func aBatchCountsUnlessEveryChangeIsIgnored() {
        let rules = IgnoredPaths(["build"])
        #expect(rules.relevant(["build/a.o", "build/b.o"]) == nil)
        #expect(rules.relevant(["build/a.o", "src/app.ts"]) == ["src/app.ts"])
        #expect(rules.relevant([]) == [], "a batch that says nothing still counts")
        #expect(IgnoredPaths.none.relevant(["build/a.o"]) == ["build/a.o"])
    }

    @Test func ignoreRulesAreTold() {
        let rules = IgnoredPaths([".venv", ".build"])
        #expect(rules.changesRules(".gitignore"))
        #expect(rules.changesRules("packages/web/.gitignore"))
        #expect(rules.changesRules(".git/info/exclude"))
        #expect(rules.changesRules(".git/index"), "a file added with -f inside an ignored folder")
        #expect(!rules.changesRules("docs/gitignore.md"))
        #expect(!rules.changesRules("src/app.gitignore"))
        #expect(!rules.changesRules(".venv/.gitignore"), "git never reads one inside an ignored folder")
        #expect(!rules.changesRules(".build/checkouts/left-pad/.gitignore"))
        #expect(IgnoredPaths.none.changesRules(".venv/.gitignore"), "not known to be ignored")
    }

    /// With `dist/*` and `!dist/keep`, git lists `dist/` whole while `dist/keep` is not there; once
    /// it is, git shows it. `dist` itself is not ignored, so nothing under it is covered.
    @Test func aNegatedRuleKeepsItsFolderCounting() throws {
        let repo = try GitRepoFixture()
        try "dist/*\n!dist/keep\n".write(toFile: repo.path + "/.gitignore", atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(atPath: repo.path + "/dist", withIntermediateDirectories: true)
        try "x\n".write(toFile: repo.path + "/dist/other.js", atomically: true, encoding: .utf8)
        let rules = IgnoredPaths.read(repo.path, launcher: repo.launcher)
        #expect(!rules.covers("dist/keep"))
        #expect(rules.covers("dist/other.js"))
        try "x\n".write(toFile: repo.path + "/dist/keep", atomically: true, encoding: .utf8)
        #expect(try repo.git("status", "--porcelain", "--untracked-files=all").contains("dist/keep"), "git shows it")
    }

    /// A `!` rule anywhere — the repository's own, or its exclude file's — leaves an ignored
    /// folder ignored, everything under it included: git re-includes nothing under one.
    @Test func aNegationElsewhereStillCoversIgnoredFolders() throws {
        let repo = try GitRepoFixture()
        try "build/\n!/.claude/\n!build/keep.o\n".write(toFile: repo.path + "/.gitignore", atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(atPath: repo.path + "/build/out", withIntermediateDirectories: true)
        try "x\n".write(toFile: repo.path + "/build/out/a.o", atomically: true, encoding: .utf8)
        try "!keep.log\n".write(toFile: repo.path + "/.git/info/exclude", atomically: true, encoding: .utf8)
        let rules = IgnoredPaths.read(repo.path, launcher: repo.launcher)
        #expect(rules.covers("build/out/a.o"))
        #expect(rules.covers("build/out/new.o"), "a file written there later")
        try "x\n".write(toFile: repo.path + "/build/keep.o", atomically: true, encoding: .utf8)
        #expect(try !repo.git("status", "--porcelain", "--untracked-files=all").contains("build/keep.o"),
                "git does not re-include a file under an ignored folder")
        #expect(rules.covers("build/keep.o"))
    }

    /// git names an ignored folder once, with `--directory`, and ignored files one by one; what is
    /// tracked or untracked and not ignored is not listed.
    @Test func gitListsTheIgnoredFoldersAndFiles() throws {
        let repo = try GitRepoFixture()
        try "build/\n*.log\n".write(toFile: repo.path + "/.gitignore", atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(atPath: repo.path + "/build/out", withIntermediateDirectories: true)
        try "x\n".write(toFile: repo.path + "/build/out/app.o", atomically: true, encoding: .utf8)
        try "x\n".write(toFile: repo.path + "/debug.log", atomically: true, encoding: .utf8)
        try "x\n".write(toFile: repo.path + "/notes.md", atomically: true, encoding: .utf8)
        let rules = IgnoredPaths.read(repo.path, launcher: repo.launcher)
        #expect(rules.entries == ["build", "debug.log"])
    }

    /// git's `--directory` also names a folder that is not ignored but holds only ignored files
    /// (Finder's `.DS_Store`, say). That folder is not covered, so a new file in it still counts.
    @Test func aFolderHoldingOnlyIgnoredFilesIsNotIgnored() throws {
        let repo = try GitRepoFixture()
        try "*.log\nnode_modules/\n:(glob)out/\n".write(toFile: repo.path + "/.gitignore", atomically: true, encoding: .utf8)
        for folder in ["logs", "deep/x", "node_modules/left-pad", ":(glob)out"] {
            try FileManager.default.createDirectory(atPath: repo.path + "/" + folder, withIntermediateDirectories: true)
        }
        try "x\n".write(toFile: repo.path + "/logs/a.log", atomically: true, encoding: .utf8)
        try "x\n".write(toFile: repo.path + "/deep/x/c.log", atomically: true, encoding: .utf8)
        try "x\n".write(toFile: repo.path + "/node_modules/left-pad/index.js", atomically: true, encoding: .utf8)
        let read = IgnoredPaths.read(repo.path, launcher: repo.launcher)
        #expect(!read.covers("logs/new.md"))
        #expect(!read.covers("deep/x/new.md"))
        #expect(read.changesRules("logs/.gitignore"), "a .gitignore there is read")
        #expect(read.covers("logs/a.log"))
        #expect(read.covers("deep/x/c.log"))
        #expect(read.covers("node_modules/left-pad/index.js"), "a folder ignored itself still is")
        try "x\n".write(toFile: repo.path + "/:(glob)out/a.js", atomically: true, encoding: .utf8)
        #expect(IgnoredPaths.read(repo.path, launcher: repo.launcher).covers(":(glob)out/b.js"), "a name like pathspec magic is asked as a path")
    }

    /// The read is an automatic one: a repository's fsmonitor runs nothing.
    @Test func theReadRunsNoFsmonitor() throws {
        let repo = try GitRepoFixture()
        let marker = (repo.path as NSString).deletingLastPathComponent + "/fsmonitor-ran"
        let script = (repo.path as NSString).deletingLastPathComponent + "/fsmonitor.sh"
        try "#!/bin/sh\ntouch '\(marker)'\nexit 1\n".write(toFile: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
        try repo.git("config", "core.fsmonitor", script)
        _ = IgnoredPaths.read(repo.path, launcher: repo.launcher)
        #expect(!FileManager.default.fileExists(atPath: marker))
    }

    @Test func aFolderThatIsNotARepositoryIgnoresNothing() throws {
        let folder = TestScratch.root.appendingPathComponent("shellforge-ignored-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let launcher = CommandLauncher { ResolvedEnvironment(variables: ["PATH": "/usr/bin:/bin", "GIT_CEILING_DIRECTORIES": TestScratch.root.path],
                                                             source: .loginShell("/bin/sh")) }
        #expect(IgnoredPaths.read(folder, launcher: launcher) == .none)
    }
}
