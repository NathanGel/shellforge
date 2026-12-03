import Testing
import Foundation
@testable import ShellforgeCore
@testable import ShellforgeTestSupport

/// A secret goes only to a helper this app launched and has not seen end.
@Suite struct HelperTrustTests {
    /// A child of this process that stays up until the test ends it.
    private func child() throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["86400"]
        try process.run()
        return process
    }

    @Test func onlyAHelperItLaunchedAndHasNotSeenEndIsTrusted() throws {
        let process = try child()
        defer { process.terminate(); process.waitUntilExit() }
        let pid = process.processIdentifier
        #expect(!HelperTrust.isLaunchedHelper(pid), "a child of this app it did not launch as its helper")
        HelperTrust.started(pid)
        #expect(HelperTrust.isLaunchedHelper(pid))
        HelperTrust.ended(pid)
        #expect(!HelperTrust.isLaunchedHelper(pid))
    }

    /// Whatever was recorded, a process that is not this app's child is not its helper: the app
    /// itself (the pid a fake server in a test has), its parent, or nothing at all.
    @Test func aProcessThatIsNotThisAppsChildIsNeverTrusted() {
        for pid in [getpid(), getppid()] {
            HelperTrust.started(pid)
            #expect(!HelperTrust.isLaunchedHelper(pid))
            HelperTrust.ended(pid)
        }
        #expect(!HelperTrust.isLaunchedHelper(0))
        #expect(!HelperTrust.isLaunchedHelper(-1))
    }

    /// The supervisor records the helper it launches, and forgets it when it ends.
    @Test func theSupervisorsHelperIsTrustedWhileItRuns() async throws {
        let logDirectory = TestScratch.root.appendingPathComponent("trust-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: logDirectory) }
        let running = Locked<pid_t>(0)
        let sup = DaemonSupervisor(python: URL(fileURLWithPath: "/bin/sh"), daemonDir: URL(fileURLWithPath: "/tmp"),
                                   socketPath: "/tmp/trust-\(UUID().uuidString.prefix(8)).sock", arguments: ["-c", "exec /bin/sleep 86400"],
                                   logURL: logDirectory.appendingPathComponent("shellforged.log"), bindDeadline: 3600) { state in
            if case .running(let pid) = state { running.withLock { $0 = pid } }
        }
        sup.start()
        #expect(await eventually { running.withLock { $0 } > 0 })
        let pid = running.withLock { $0 }
        #expect(HelperTrust.isLaunchedHelper(pid))
        sup.stop()
        #expect(await eventually { !HelperTrust.isLaunchedHelper(pid) })
    }
}
