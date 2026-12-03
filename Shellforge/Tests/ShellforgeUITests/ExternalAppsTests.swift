import AppKit
import Foundation
import Testing
@testable import ShellforgeCore
@testable import ShellforgeUI

/// AiTerm's Open in Finder and Open in VS Code: each row hands its own folder over — a project its
/// checkout, a task or review its worktree, a terminal its project's folder — and VS Code's items
/// are absent, not greyed, when it is not installed.
@Suite struct ExternalAppsTests {
    private let project = Project(name: "api", path: "/api")

    @Test func eachRowOpensItsOwnFolder() {
        let task = TaskItem(projectId: project.id, title: "Login", branch: "feat/login", worktreePath: "/api/.worktrees/login", baseBranch: "main")
        let terminal = TerminalItem(projectId: project.id, name: "logs")
        #expect(OpenIn.folder(of: .project(project)) == "/api")
        #expect(OpenIn.folder(of: .task(task)) == "/api/.worktrees/login")
        #expect(OpenIn.folder(of: .terminal(terminal, project: project)) == "/api")
        #expect(OpenIn.items(folder: "/api", vsCodeInstalled: true) == [
            OpenIn.Item(title: "Open in Finder", app: .finder, folder: "/api"),
            OpenIn.Item(title: "Open in VS Code", app: .vsCode, folder: "/api"),
        ])
    }

    /// A row with no folder offers no Open in: Finder would open at /.
    @Test func anEmptyFolderOffersNoOpenIn() {
        #expect(OpenIn.items(folder: "", vsCodeInstalled: true).isEmpty)
    }

    @Test func vsCodeItemsAreAbsentWithoutIt() {
        #expect(OpenIn.items(folder: "/api", vsCodeInstalled: false).map(\.title) == ["Open in Finder"])
    }

    /// A file of the Files panel opens in VS Code as a file, not a folder.
    @Test func aFileOpensInVSCodeAsAFile() {
        #expect(OpenIn.vsCodeItem(file: "/demo/src/app.ts", vsCodeInstalled: true)
            == OpenIn.Item(title: "Open in VS Code", app: .vsCode, folder: "/demo/src/app.ts", isDirectory: false))
        #expect(OpenIn.vsCodeItem(file: "/demo/src/app.ts", vsCodeInstalled: false) == nil)
    }

    /// Open in Finder never opens a package, which would launch it: a cloned repository's
    /// `Tool.app` folder is selected in Finder, as a file is, while a plain folder is opened.
    @Test func openInFinderNeverLaunchesAnApp() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("open-in-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("Tool.app/Contents/MacOS")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("notes.md")
        try Data().write(to: file)
        #expect(OpenIn.finderShow(at: root.path) == .folder)
        #expect(OpenIn.finderShow(at: root.appendingPathComponent("Tool.app").path) == .selected)
        #expect(OpenIn.finderShow(at: file.path) == .selected)
    }
}
