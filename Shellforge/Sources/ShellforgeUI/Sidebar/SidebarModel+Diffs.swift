// Ported from AiTerm (app/Sources/AiTerm/CheckoutMonitor.swift: diffByTask), GPLv3, Laurens D'Hondt.
import AppKit
import Foundation
import ShellforgeCore

extension SidebarModel {
    /// Reads every shown task's lines against its base, off the main actor, one read at a time; the
    /// app's tick asks every second while the window can be seen and draws the badges. `DiffStats`
    /// watches each checkout asked for and keeps its answer until something in it changes (at
    /// least 5 s — 30 s in the `background`, while the app is not active — between reads), so an
    /// untouched worktree runs no git however many windows ask. A task in a collapsed project, or
    /// whose badge is scrolled out of view, draws no badge and is not read: its last answer is kept
    /// for when it shows again, which reads it at once. Published only when something changed.
    public func refreshDiffs(background: Bool = false) async {
        guard !readingDiffs else { return }
        readingDiffs = true
        defer { readingDiffs = false }
        let workspace = document.workspace
        let (all, stats) = (workspace.tasks, diffStats)
        let shown = Self.tasksShowingDiffs(in: workspace, onScreen: diffBadgesOnScreen.map { Set($0.keys) })
        let read = await BackgroundWork.run(on: Self.diffQueue) { stats.diffs(for: shown, keeping: all, background: background) }
        // A folded task keeps the badge it had; one gone from the workspace loses it.
        let shownIds = Set(shown.map(\.id)), allIds = Set(all.map(\.id))
        var found = read
        for (id, diff) in diffs where !shownIds.contains(id) && allIds.contains(id) { found[id] = diff }
        if found != diffs { diffs = found }
    }

    /// Where the badges are read: at utility QoS, as a background poll is, not ahead of what the
    /// person asked for.
    nonisolated static let diffQueue = DispatchQueue.global(qos: .utility)

    /// The tasks whose badge can be seen: those of a project that is not collapsed and, once badges
    /// have told it (`onScreen`), whose badge is on screen.
    nonisolated static func tasksShowingDiffs(in workspace: Workspace, onScreen: Set<UUID>? = nil) -> [TaskItem] {
        let open = Set(workspace.projects.filter { !$0.collapsed }.map(\.id))
        return workspace.tasks.filter { open.contains($0.projectId) && (onScreen?.contains($0.id) ?? true) }
    }

    /// A task's VS Code badge came on screen or left it. Counted rather than set: a row redrawn can
    /// show its new badge before the old one goes.
    func diffBadge(_ task: UUID, onScreen: Bool) {
        var counts = diffBadgesOnScreen ?? [:]
        let count = (counts[task] ?? 0) + (onScreen ? 1 : -1)
        counts[task] = count > 0 ? count : nil
        diffBadgesOnScreen = counts
    }
}

extension ShellforgeSidebar {
    /// Whether the sidebar `view` draws diff badges now: they are the VS Code badge's, so VS Code
    /// is installed, and they are in Sessions, so that is its panel.
    @MainActor
    public static func drawsDiffBadges(in view: NSView) -> Bool {
        drawsDiffBadges(vsCodeInstalled: OpenIn.vsCodeInstalled, panel: shownPanel(of: view))
    }

    /// A sidebar whose panel isn't known draws them, as Sessions does.
    nonisolated static func drawsDiffBadges(vsCodeInstalled: Bool, panel: ActivityPanel?) -> Bool {
        vsCodeInstalled && (panel ?? .sessions) == .sessions
    }
}
