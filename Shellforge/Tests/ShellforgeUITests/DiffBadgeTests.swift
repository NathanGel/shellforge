// Ported from AiTerm (app/Sources/AiTermCore/Sidebar/SidebarModel.swift: BaseDiff), GPLv3, Laurens D'Hondt.
import Combine
import Foundation
import Testing
@testable import ShellforgeCore
@testable import ShellforgeUI
@testable import ShellforgeTestSupport

/// A task row's VS Code badge carries `+n −m`: its worktree's lines against its base, read off
/// the main actor and published only when they change.
@MainActor @Suite struct DiffBadgeTests {
    private func model() async throws -> (SidebarModel, TaskItem) {
        let repo = try await GitRepoForUI()
        let document = WorkspaceDocument(store: WorkspaceStore(folder: TestScratch.root.appendingPathComponent("diff-\(UUID().uuidString)")))
        let model = SidebarModel(host: FakeTerminalHost(), document: document, launcher: repo.launcher, jiraSettings: { nil })
        model.diffStats = DiffStats(git: LauncherGit(launcher: repo.launcher), ttl: 0)
        await model.addProject(folder: repo.path)
        let project = try #require(document.workspace.projects.first)
        let task = try await BackgroundWork.run { try TaskWorktrees.create(title: "Fix login", in: project, base: "main", launcher: repo.launcher) }
        try document.update { $0.tasks.append(task) }
        return (model, task)
    }

    /// A background poll: the badges are read at utility QoS, behind what the person asked for.
    @Test func badgesAreReadAtUtility() {
        #expect(SidebarModel.diffQueue.qos.qosClass == .utility)
    }

    @Test func diffsAreReadForEachTask() async throws {
        let (model, task) = try await model()
        try "a\nb\n".write(toFile: task.worktreePath + "/new.txt", atomically: true, encoding: .utf8)
        await model.refreshDiffs()
        #expect(model.diffs[task.id] == DiffStat(added: 2, removed: 0))
    }

    @Test func anUnchangedDiffRedrawsNothing() async throws {
        let (model, task) = try await model()
        await model.refreshDiffs()
        #expect(model.diffs[task.id] == DiffStat(added: 0, removed: 0))
        // The project's provider is looked up in the background too; its redraw is not this one.
        await eventually { model.providers[task.projectId] != nil }
        var count = 0
        let subscription = model.objectWillChange.sink { count += 1 }
        await model.refreshDiffs()
        #expect(count == 0)
        _ = subscription
    }

    /// A collapsed project's tasks draw no badge and are not read; each keeps its last badge, and
    /// opening the project reads it at once.
    @Test func aCollapsedProjectsTasksAreNotRead() async throws {
        let (model, task) = try await model()
        await model.refreshDiffs()
        #expect(model.diffs[task.id] == DiffStat(added: 0, removed: 0))
        model.toggleCollapsed(task.projectId)
        #expect(SidebarModel.tasksShowingDiffs(in: model.document.workspace).isEmpty)
        try "a\nb\n".write(toFile: task.worktreePath + "/new.txt", atomically: true, encoding: .utf8)
        await model.refreshDiffs()
        #expect(model.diffs[task.id] == DiffStat(added: 0, removed: 0), "folded: kept, not read")
        model.toggleCollapsed(task.projectId)
        #expect(await eventually { model.diffs[task.id] == DiffStat(added: 2, removed: 0) }, "opened: read without a tick")
    }

    /// Once badges tell where they are, a task whose badge is scrolled away is not read; it keeps
    /// its last badge, and is read again when its badge is back. A row redrawn can show its new
    /// badge before the old one goes: still on screen.
    @Test func aBadgeOffScreenIsNotRead() async throws {
        let (model, task) = try await model()
        model.diffBadge(task.id, onScreen: true)
        await model.refreshDiffs()
        #expect(model.diffs[task.id] == DiffStat(added: 0, removed: 0))
        model.diffBadge(task.id, onScreen: true)
        model.diffBadge(task.id, onScreen: false)
        try "a\nb\n".write(toFile: task.worktreePath + "/new.txt", atomically: true, encoding: .utf8)
        await model.refreshDiffs()
        #expect(model.diffs[task.id] == DiffStat(added: 2, removed: 0), "one of its two badges still shows")
        model.diffBadge(task.id, onScreen: false)
        try "a\nb\nc\n".write(toFile: task.worktreePath + "/new.txt", atomically: true, encoding: .utf8)
        await model.refreshDiffs()
        #expect(model.diffs[task.id] == DiffStat(added: 2, removed: 0), "scrolled away: kept, not read")
        model.diffBadge(task.id, onScreen: true)
        await model.refreshDiffs()
        #expect(model.diffs[task.id] == DiffStat(added: 3, removed: 0))
    }

    /// The badges are VS Code's, in Sessions: without VS Code, or with another panel selected,
    /// none is drawn and none read.
    @Test func badgesAreDrawnOnlyWithVSCodeInSessions() {
        #expect(ShellforgeSidebar.drawsDiffBadges(vsCodeInstalled: true, panel: .sessions))
        #expect(ShellforgeSidebar.drawsDiffBadges(vsCodeInstalled: true, panel: nil))
        #expect(!ShellforgeSidebar.drawsDiffBadges(vsCodeInstalled: true, panel: .git))
        #expect(!ShellforgeSidebar.drawsDiffBadges(vsCodeInstalled: false, panel: .sessions))
    }

    /// Nothing changed, no base or no answer: the plain badge and its plain help.
    @Test func theBadgeHelpNamesTheBase() {
        #expect(VSCodeBadge.help(diff: DiffStat(added: 12, removed: 3), base: "main") == "Open in VS Code \u{2014} 12 added, 3 removed against main")
        #expect(VSCodeBadge.help(diff: DiffStat(added: 0, removed: 4), base: "develop") == "Open in VS Code \u{2014} 4 removed against develop")
        #expect(VSCodeBadge.help(diff: DiffStat(added: 0, removed: 0), base: "main") == "Open in VS Code")
        #expect(VSCodeBadge.help(diff: nil, base: "main") == "Open in VS Code")
        #expect(VSCodeBadge.help(diff: DiffStat(added: 1, removed: 0), base: "") == "Open in VS Code")
    }
}
