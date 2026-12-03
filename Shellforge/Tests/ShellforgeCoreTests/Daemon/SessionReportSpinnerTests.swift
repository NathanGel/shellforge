import Foundation
import Testing
@testable import ShellforgeCore

/// A title spinner's next frame is not worth a list sent to the helper; a spinner that starts or
/// stops, or any other change, is.
@Suite struct SessionReportSpinnerTests {
    private func report(_ title: String, jobPid: Int? = 42) -> SessionReport {
        SessionReport(sessionId: "s1", windowId: "w1", tabIndex: 0, commandLine: "codex", jobPid: jobPid, title: title,
                      cwd: "/tmp/example", active: true, task: nil, project: nil)
    }

    @Test func anotherSpinnerFrameIsTheSameList() {
        #expect(SessionReport.sameForHelper([report("⠋ Fix the parser")], [report("⠙ Fix the parser")]))
        #expect(SessionReport.sameForHelper([report("✶ Fix the parser")], [report("✻ Fix the parser")]))
    }

    @Test func aSpinnerStartingOrStoppingIsAChange() {
        #expect(!SessionReport.sameForHelper([report("⠋ Fix the parser")], [report("Fix the parser")]))
        #expect(!SessionReport.sameForHelper([report("Fix the parser")], [report("⠋ Fix the parser")]))
    }

    @Test func anyOtherChangeIsAChange() {
        #expect(!SessionReport.sameForHelper([report("⠋ Fix the parser")], [report("⠙ Fix the lexer")]))
        #expect(!SessionReport.sameForHelper([report("⠋ Fix the parser")], [report("⠙ Fix the parser", jobPid: 43)]))
        #expect(!SessionReport.sameForHelper([report("a")], [report("a"), report("b")]))
        #expect(!SessionReport.sameForHelper(nil, []))
        #expect(SessionReport.sameForHelper([], []))
    }

    /// The steady frame is still Braille, so the helper still reads a Codex title as spinning.
    @Test func theSteadyFrameKeepsItsKind() {
        let braille = SessionReport.steadySpinner("⠙ Working").unicodeScalars.first?.value ?? 0
        #expect((0x2800...0x28FF).contains(braille))
        #expect(SessionReport.steadySpinner("Plain title") == "Plain title")
        #expect(SessionReport.steadySpinner("") == "")
    }
}
