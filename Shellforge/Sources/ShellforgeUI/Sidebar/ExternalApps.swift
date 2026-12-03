// Ported from AiTerm (app/Sources/AiTerm/ExternalApps.swift), GPLv3, Laurens D'Hondt.
import AppKit
import ShellforgeCore
import ShellforgeDesign
import SwiftUI

/// The two things a row can hand a folder to, and VS Code a file. VS Code is looked up once by
/// bundle id, so its badge and menu items can simply be absent when it is not installed.
public enum OpenIn {
    public enum App: Equatable, Sendable { case finder, vsCode }

    public struct Item: Equatable, Sendable {
        public let title: String
        public let app: App
        /// What is handed over: a folder, or a file when `isDirectory` is false.
        public let folder: String
        public var isDirectory = true
    }

    /// The rows that hand a folder over.
    public enum Row {
        case project(Project), task(TaskItem), terminal(TerminalItem, project: Project)
    }

    /// A project its checkout, a task or review its worktree, a terminal its project's folder.
    public static func folder(of row: Row) -> String {
        switch row {
        case .project(let project): project.path
        case .task(let task): task.worktreePath
        case .terminal(_, let project): project.path
        }
    }

    /// None for a row with no folder yet: Finder would open at /.
    public static func items(folder: String, vsCodeInstalled: Bool) -> [Item] {
        guard !folder.isEmpty else { return [] }
        return [Item(title: "Open in Finder", app: .finder, folder: folder)]
            + (vsCodeInstalled ? [Item(title: "Open in VS Code", app: .vsCode, folder: folder)] : [])
    }

    /// A file's Open in VS Code; none when VS Code is not installed.
    public static func vsCodeItem(file: String, vsCodeInstalled: Bool) -> Item? {
        guard vsCodeInstalled, !file.isEmpty else { return nil }
        return Item(title: "Open in VS Code", app: .vsCode, folder: file, isDirectory: false)
    }

    static let vsCodeBundleId = "com.microsoft.VSCode"
    /// Looked up once, as AiTerm does: an install while Shellforge runs shows at the next launch.
    static let vsCode: URL? = NSWorkspace.shared.urlForApplication(withBundleIdentifier: vsCodeBundleId)
    static var vsCodeInstalled: Bool { vsCode != nil }

    @MainActor
    static func open(_ item: Item) {
        let url = URL(fileURLWithPath: item.folder, isDirectory: item.isDirectory)
        switch item.app {
        case .finder: showInFinder(item.folder)
        case .vsCode:
            guard let app = vsCode else { return }
            NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        }
    }
}

extension OpenIn {
    /// How Finder shows `path`: a plain folder opened, anything else (a file, or a package such as
    /// `Tool.app`) selected in its folder. Never `NSWorkspace.open`, which launches a package: a
    /// cloned repository's `Tool.app` carries no quarantine, so nothing would stop it running.
    enum FinderShow: Equatable { case folder, selected }

    static func finderShow(at path: String) -> FinderShow {
        var isDirectory: ObjCBool = false
        let isFolder = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
        return isFolder && !NSWorkspace.shared.isFilePackage(atPath: path) ? .folder : .selected
    }

    @MainActor
    static func showInFinder(_ path: String) {
        switch finderShow(at: path) {
        case .folder: NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
        case .selected: NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        }
    }
}

/// A row's Open in Finder and Open in VS Code, for its context menu.
struct OpenInMenuItems: View {
    let folder: String

    var body: some View {
        ForEach(OpenIn.items(folder: folder, vsCodeInstalled: OpenIn.vsCodeInstalled), id: \.title) { item in
            Button(item.title) { OpenIn.open(item) }
        }
    }
}

/// The VS Code badge on a task or terminal row, when it is installed. A task's carries AiTerm's
/// `+n −m`, its worktree's lines against its base, named in the help rather than the badge.
struct VSCodeBadge: View {
    let folder: String
    var diff: DiffStat? = nil
    var base = ""
    /// False on a row too narrow for the counts: the mark alone, its tooltip still saying them.
    var showsCounts = true
    /// Told when the badge comes on screen (true) and leaves it: only a task whose badge is drawn
    /// has its diff read.
    var onScreen: (Bool) -> Void = { _ in }

    var body: some View {
        if OpenIn.vsCodeInstalled {
            Badge(nil, icon: .brand(Palette.vscode), help: Self.help(diff: diff, base: base),
                  diff: Self.shown(showsCounts ? diff : nil, base: base).map { Badge.Diff(added: $0.added, removed: $0.removed) }, style: .quiet,
                  action: { OpenIn.open(OpenIn.Item(title: "Open in VS Code", app: .vsCode, folder: folder)) })
                .onAppear { onScreen(true) }
                .onDisappear { onScreen(false) }
        }
    }

    /// A diff worth drawing: a base to measure against, and something changed.
    private static func shown(_ diff: DiffStat?, base: String) -> DiffStat? {
        guard !base.isEmpty, let diff, !diff.isEmpty else { return nil }
        return diff
    }

    /// AiTerm's `BaseDiff.help`: "Open in VS Code — 12 added, 3 removed against main".
    static func help(diff: DiffStat?, base: String) -> String {
        guard let stat = shown(diff, base: base) else { return "Open in VS Code" }
        let counts = (stat.added > 0 ? ["\(stat.added) added"] : []) + (stat.removed > 0 ? ["\(stat.removed) removed"] : [])
        return "Open in VS Code \u{2014} " + counts.joined(separator: ", ") + " against " + base
    }
}
