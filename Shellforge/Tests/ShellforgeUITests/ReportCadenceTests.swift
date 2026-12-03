import Foundation
import Testing
@testable import ShellforgeUI

/// The report tick runs each second only while a window of the app can be seen.
@Suite struct ReportCadenceTests {
    @Test func aShownWindowReadsEachSecond() {
        #expect(ReportCadence.interval(appHidden: false, anyWindowShown: true) == 1)
    }

    @Test func aHiddenOrCoveredAppReadsLessOften() {
        #expect(ReportCadence.interval(appHidden: true, anyWindowShown: true) == ReportCadence.unseen)
        #expect(ReportCadence.interval(appHidden: false, anyWindowShown: false) == ReportCadence.unseen)
        #expect(ReportCadence.unseen > ReportCadence.shown)
        // Still read: a job's exit has no notification, and the Dock badge must still move.
        #expect(ReportCadence.unseen <= 5)
    }

    @Test func theToleranceIsHalfTheInterval() {
        #expect(ReportCadence.tolerance(for: 1) == 0.5)
    }
}
