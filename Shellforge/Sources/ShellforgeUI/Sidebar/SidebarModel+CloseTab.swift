import Foundation
import ShellforgeCore

/// Close Tab, from a tab row or a task's row — Close Pane on a tab split with ⌘D, which closes its
/// focused pane as iTerm2's Close does. A task's last pane anywhere asks first: the task stays, its
/// worktree and branch kept to reopen from its row, unless deleting them is ticked.
extension SidebarModel {
    public func closeTab(_ row: String) {
        // The row's tab as the window has it now, by tab id: focusing another pane renames its session.
        let live = liveTab(row)
        let id = live?.id ?? row
        if let live, live.paneCount > 1 {
            // The focused pane is its task's last, in a tab shared with another task's: ask first.
            if let task = live.taskId, host.paneCount(ofTask: task) <= 1 {
                sheetRequests.send(.closeLastTab(task: task, tab: id, paneOnly: true))
                return
            }
            host.closePane(ofTab: id)
            return
        }
        if let task = tree.projects.lazy.flatMap(\.tasks).first(where: { $0.tabs.contains { $0.id == id } }),
           host.paneCount(ofTask: task.id) <= 1 {
            sheetRequests.send(.closeLastTab(task: task.id, tab: id))
            return
        }
        host.close(tab: id)
    }

    /// A task row's Close: the task's tab now selected, else its first.
    public func closeCurrentTab(ofTask id: UUID) {
        guard let tab = currentTab(ofTask: id) else { return }
        // Another tab in front: this one comes forward first, so the pane that closes is seen.
        if host.tabs.first(where: { $0.id == host.selectedTabId })?.tabId != tab.tabId { host.select(tab: tab.id) }
        closeTab(tab.id)
    }

    /// "Close Pane" for a split tab, "Close Tab" otherwise. Read from the tabs as last drawn, never
    /// from the window: every row asks while SwiftUI draws it, and the window's tabs are read
    /// pane by pane. A split or a closed pane refreshes the tree, and the title with it.
    public func closeTitle(ofTab id: String) -> String {
        (drawnTabs.first { $0.id == id }?.paneCount ?? 1) > 1 ? "Close Pane" : "Close Tab"
    }

    /// Every tab the last refresh drew, in any row.
    private var drawnTabs: [TabSnapshot] {
        tree.projects.flatMap { $0.tasks.flatMap(\.tabs) + $0.terminals.flatMap(\.tabs) } + tree.otherTabs + tree.panelTabs
    }

    /// The window's tab now, for a row drawn at the last refresh.
    private func liveTab(_ row: String) -> TabSnapshot? {
        let tabs = host.tabs
        let tabId = drawnTabs.first { $0.id == row }?.tabId
        return tabs.first { $0.id == row } ?? tabId.flatMap { id in tabs.first { $0.tabId == id } }
    }

    /// As `closeTitle(ofTab:)`, for the task's tab that `closeCurrentTab(ofTask:)` would close,
    /// by the selected tab as last drawn.
    public func closeTitle(ofTask id: UUID) -> String {
        guard let task = tree.projects.lazy.flatMap(\.tasks).first(where: { $0.id == id }) else { return "Close Tab" }
        let tab = task.tabs.first { $0.id == drawnTabId } ?? task.tabs.first
        return tab.map { closeTitle(ofTab: $0.id) } ?? "Close Tab"
    }

    /// By tab id, read from the window now: focusing another pane renames the tab's session.
    private func currentTab(ofTask id: UUID) -> TabSnapshot? {
        guard let task = tree.projects.lazy.flatMap(\.tasks).first(where: { $0.id == id }) else { return nil }
        let selected = host.selectedTabId
        let current = host.tabs.first { $0.id == selected }?.tabId
        return task.tabs.first(where: { $0.tabId == current }) ?? task.tabs.first
    }
}
