// Ported from AiTerm (app/Tests/AiTermTests/StatusMarkTests.swift), GPLv3, Laurens D'Hondt.
import AppKit
import SwiftUI
import ShellforgeDesign
import Testing
@testable import ShellforgeTestSupport
@testable import ShellforgeCore
@testable import ShellforgeUI

@MainActor
struct StatusMarkTests {
    private let size: CGFloat = 40

    /// A test's window is never on screen: it counts as seen unless a test says otherwise.
    init() { StatusMarkSpinnerView.windowIsSeen = { _ in true } }

    @Test func spinnerRotationUsesAContinuousSharedClock() {
        let start = Date(timeIntervalSinceReferenceDate: 220)
        let quarterTurn = start.addingTimeInterval(0.275)
        let nextCycle = start.addingTimeInterval(1.1)
        let startRotation = StatusMark.spinnerRotation(at: start)
        let quarterRotation = StatusMark.spinnerRotation(at: quarterTurn)
        let nextCycleRotation = StatusMark.spinnerRotation(at: nextCycle)
        let quarterAdvance = (quarterRotation - startRotation + 360)
            .truncatingRemainder(dividingBy: 360)

        #expect(abs(quarterAdvance - 90) < 0.0001)
        let cycleDifference = abs(nextCycleRotation - startRotation)
        #expect(min(cycleDifference, 360 - cycleDifference) < 0.0001)
    }

    private func solidFillRatio(for status: SessionState, color: Color) throws -> Double {
        let view = StatusMark(status: status, size: size)
            .background(Color.black)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: size, height: size)
        host.appearance = NSAppearance(named: .darkAqua)
        host.layoutSubtreeIfNeeded()

        let bitmap = try #require(Snapshot.bitmap(of: host))
        let expected = try #require(NSColor(color).usingColorSpace(.sRGB))
        let scale = CGFloat(bitmap.pixelsWide) / size
        let center = CGFloat(bitmap.pixelsWide - 1) / 2
        let sampleRadius = size * scale * 0.3
        var matching = 0
        var sampled = 0

        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                guard hypot(CGFloat(x) - center, CGFloat(y) - center) <= sampleRadius,
                      let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                sampled += 1
                let difference = abs(pixel.redComponent - expected.redComponent)
                    + abs(pixel.greenComponent - expected.greenComponent)
                    + abs(pixel.blueComponent - expected.blueComponent)
                if difference < 0.08 { matching += 1 }
            }
        }

        return Double(matching) / Double(sampled)
    }

    /// Only a dot the daemon is guessing says so: a custom agent's that no hook has reported for.
    @Test func guessedTooltipOnlyWhenGuessed() {
        func session(_ agent: SessionAgent, _ state: SessionState = .working, reportedAt: Double? = nil, id: String = "s1") -> SessionInfo {
            SessionInfo(sessionId: id, windowId: "w", tabIndex: 0, taskId: nil, projectId: nil, agent: agent, model: nil, state: state,
                        title: "t", cwd: "/", reportedAt: reportedAt)
        }
        #expect(StatusMark.guessedHelp == "Status guessed from the terminal")
        let unreported = [session(.custom("gemini"))]
        #expect(TaskStatus.isGuessed(unreported))
        #expect(StatusMark.help(guessed: TaskStatus.isGuessed(unreported)) == "Status guessed from the terminal")
        #expect(!TaskStatus.isGuessed([session(.custom("gemini"), reportedAt: 1_800_000_000)]))
        #expect(!TaskStatus.isGuessed([session(.claude)]))
        #expect(StatusMark.help(guessed: false) == nil, "no tooltip at all, not an empty one")
        // Idle says nothing to guess; and a row whose dot comes from an exact report is not a guess.
        #expect(!TaskStatus.isGuessed([session(.custom("gemini"), .idle)]))
        #expect(!TaskStatus.isGuessed([session(.custom("gemini")), session(.claude, .needsInput, id: "s2")]))
        #expect(!TaskStatus.isGuessed([session(.custom("gemini")), session(.claude, .working, id: "s2")]))
        #expect(TaskStatus.isGuessed([session(.custom("gemini"), .needsInput), session(.claude, .working, id: "s2")]))
    }

    @Test func doneIsASolidBlueDot() throws {
        #expect(try solidFillRatio(for: .done, color: Palette.done) > 0.98)
    }

    @Test func needsInputIsASolidAmberDot() throws {
        #expect(try solidFillRatio(for: .needsInput, color: Palette.amber) > 0.98)
    }

    /// The arc's seed time, set by hand: the arcs take their phase from `StatusMark.testClock`
    /// when they go on screen, so a test can read it against a known time. The turn itself is the
    /// render server's, which no test can step through; the tests read the layer's animation and
    /// work out where it puts the arc instead (`StatusMarkSpinnerView.shownRotation`).
    private final class ArcClock: Sendable {
        private let time = Locked(Date(timeIntervalSinceReferenceDate: 800_000_000))
        var now: Date { time.withLock { $0 } }

        init() { StatusMark.testClock.withLock { [time] in $0 = { time.withLock { $0 } } } }

        /// Hands the wall clock back; every test that makes one calls it before it returns.
        func end() { StatusMark.testClock.withLock { $0 = nil } }

        func move(by seconds: TimeInterval) { time.withLock { $0 += seconds } }
    }

    private func hosting(_ view: some View) -> NSHostingView<some View> {
        let host = NSHostingView(rootView: view.background(Color.black))
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = NSRect(x: 0, y: 0, width: size, height: size)
        return host
    }

    /// A window for the mark: the arc turns only while it is in one.
    private func hostInWindow(_ view: some View) -> (NSWindow, NSHostingView<some View>) {
        let host = hosting(view)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return (window, host)
    }

    @Observable fileprivate final class StatusModel {
        var status = SessionState.working
        var surface = Surface.sidebar
    }

    fileprivate struct Mark: View {
        let model: StatusModel
        let size: CGFloat
        var body: some View { StatusMark(status: model.status, size: size).surface(model.surface) }
    }

    private func spinners(in view: NSView) -> [StatusMarkSpinnerView] {
        view.layoutSubtreeIfNeeded()
        var found: [StatusMarkSpinnerView] = []
        func visit(_ view: NSView) {
            if let spinner = view as? StatusMarkSpinnerView { found.append(spinner) }
            view.subviews.forEach(visit)
        }
        visit(view)
        return found
    }

    private func circularDistance(_ a: Double, _ b: Double) -> Double {
        abs((a - b + 540).truncatingRemainder(dividingBy: 360) - 180)
    }

    /// The arc turns on one Core Animation animation, endlessly, a turn every `spinDuration`,
    /// clockwise: not on SwiftUI, which would render the view and lay the window out every frame.
    @Test func aWorkingMarkTurnsOnCoreAnimation() throws {
        let clock = ArcClock()
        defer { clock.end() }
        let (window, host) = hostInWindow(StatusMark(status: .working, size: size))
        defer { window.close() }
        let spinner = try #require(spinners(in: host).first)
        let turn = try #require(spinner.turn, "a working mark in a window turns")
        #expect(turn.repeatCount == .infinity)
        #expect(turn.duration == StatusMark.spinDuration)
        #expect(turn.isAdditive)
        #expect(turn.byValue as? Double == -2 * .pi, "one full turn, clockwise")
    }

    /// Many working marks cost SwiftUI no work as time passes: rendering the host again and again
    /// updates none of their views.
    @Test func manyWorkingMarksAreNotUpdatedAsTheyTurn() throws {
        let marks = HStack(spacing: 0) {
            ForEach(0..<20, id: \.self) { _ in StatusMark(status: .working, size: size) }
            ForEach(0..<20, id: \.self) { _ in StatusMark(status: .idle, size: size) }
        }
        let (window, host) = hostInWindow(marks)
        defer { window.close() }
        #expect(spinners(in: host).count == 20)
        host._renderForTest(interval: 0)
        let before = StatusMark.arcEvaluations
        for frame in 1...15 { host._renderForTest(interval: Double(frame) * 0.55 / 15) }
        #expect(StatusMark.arcEvaluations - before == 0, "twenty arcs were updated \(StatusMark.arcEvaluations - before) times in 0.55 s")
    }

    /// An arc starts at the clock's phase, so every working mark shows the same one, and stays
    /// on the clock as it turns.
    @Test func anArcIsOnTheClock() throws {
        let clock = ArcClock()
        defer { clock.end() }
        clock.move(by: 0.37)
        let (window, host) = hostInWindow(StatusMark(status: .working, size: size))
        defer { window.close() }
        let spinner = try #require(spinners(in: host).first)
        let begin = try #require(spinner.turn).beginTime
        let seedTime = spinner.layer!.sublayers!.first!.convertTime(begin, to: nil)
        let atSeed = try #require(spinner.shownRotation(atMediaTime: seedTime))
        #expect(circularDistance(atSeed, StatusMark.spinnerRotation(at: clock.now)) < 0.5)
        let later = try #require(spinner.shownRotation(atMediaTime: seedTime + 0.275))
        #expect(circularDistance(later, StatusMark.spinnerRotation(at: clock.now.addingTimeInterval(0.275))) < 0.5)
    }

    /// The arc is drawn where SwiftUI drew it: 15 % of the circle, clockwise from three o'clock,
    /// turned clockwise by the clock's phase. Read off the pixels (y down, so clockwise is a
    /// positive angle) at the seed, before the render server has turned it: the bright pixels'
    /// direction, less the arc's own midpoint (27 degrees), is the clock's rotation.
    @Test func theArcIsDrawnAtTheClocksPhase() throws {
        let clock = ArcClock()
        defer { clock.end() }
        for offset in [0.1, 0.4, 0.8] {
            clock.move(by: offset)
            let (window, host) = hostInWindow(StatusMark(status: .working, size: size))
            defer { window.close() }
            let spinner = try #require(spinners(in: host).first)
            let bitmap = try #require(Snapshot.bitmap(of: spinner))
            let centre = CGFloat(bitmap.pixelsWide - 1) / 2
            var sumX = 0.0, sumY = 0.0, bright = 0
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide {
                    guard let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                          pixel.alphaComponent > 0.5, pixel.redComponent > 0.35 else { continue }
                    let direction = atan2(CGFloat(y) - centre, CGFloat(x) - centre)
                    sumX += Double(cos(direction)); sumY += Double(sin(direction)); bright += 1
                }
            }
            #expect(bright > 0, "the arc is drawn")
            let measured = atan2(sumY, sumX) * 180 / .pi - 27
            #expect(circularDistance(measured, StatusMark.spinnerRotation(at: clock.now)) < 12,
                    "the arc is at \(measured) degrees, the clock at \(StatusMark.spinnerRotation(at: clock.now))")
        }
    }

    /// The spell after a pause turns too. An animation flag that outlived the working branch once
    /// latched on, and every later spell drew a still arc (docs/status-model.md, "The frozen
    /// spinner"); each spell's arc is a view of its own now, with a turn of its own.
    @Test func aMarkThatWorksAgainTurnsAgain() throws {
        let model = StatusModel()
        let (window, host) = hostInWindow(Mark(model: model, size: size))
        defer { window.close() }
        #expect(spinners(in: host).first?.turn != nil)
        model.status = .done
        host._renderForTest(interval: 0.2)
        #expect(spinners(in: host).isEmpty)
        model.status = .working
        host._renderForTest(interval: 0.4)
        #expect(spinners(in: host).first?.turn != nil, "the second spell's arc turns")
    }

    /// A row's hover or selection changes the surface, which updates the arc. The arc must carry on
    /// from where it was, not take a fresh seed: each re-seed shifted its phase (by hundreds of
    /// degrees, in the first version), so marks that had been in step stopped being so.
    @Test func aSurfaceChangeLeavesTheArcInPhase() throws {
        let clock = ArcClock()
        defer { clock.end() }
        let model = StatusModel()
        let (window, host) = hostInWindow(Mark(model: model, size: size))
        defer { window.close() }
        let turn = try #require(spinners(in: host).first?.turn)
        for surface in [Surface.hover, .accent, .sidebar] {
            model.surface = surface
            clock.move(by: 0.17)
            host._renderForTest(interval: 0.17)
            let now = try #require(spinners(in: host).first?.turn)
            #expect(now.beginTime == turn.beginTime, "the surface \(surface) restarted the turn")
        }
    }

    /// A list recycles a row's cell: the view leaves its window and comes back. The arc stops while
    /// out of a window, and turns again on the clock's phase when it is back.
    @Test func aRecycledMarkTurnsAgainOnTheClock() throws {
        let clock = ArcClock()
        defer { clock.end() }
        let model = StatusModel()
        let (window, host) = hostInWindow(Mark(model: model, size: size))
        defer { window.close() }
        let spinner = try #require(spinners(in: host).first)
        window.contentView = NSView()
        #expect(spinner.turn == nil, "out of a window, nothing turns")
        clock.move(by: 0.3)
        window.contentView = host
        let turn = try #require(spinner.turn, "the recycled arc turns")
        let seedTime = spinner.layer!.sublayers!.first!.convertTime(turn.beginTime, to: nil)
        let atSeed = try #require(spinner.shownRotation(atMediaTime: seedTime))
        #expect(circularDistance(atSeed, StatusMark.spinnerRotation(at: clock.now)) < 0.5,
                "the recycled arc was \(atSeed) degrees, not on the clock")
    }

    /// A filter chip's working mark stands for a state: it is a still arc, and nothing turns.
    @Test func aChipsWorkingMarkIsStill() throws {
        let (window, host) = hostInWindow(StatusMark(status: .working, size: size, turns: false))
        defer { window.close() }
        #expect(spinners(in: host).isEmpty)
    }

    /// Marks kept behind another panel draw a still arc, and turn again when it is shown.
    @Test func marksBehindAnotherPanelAreStill() throws {
        let model = PanelModel()
        let (window, host) = hostInWindow(Panel(model: model, size: size))
        defer { window.close() }
        #expect(spinners(in: host).count == 1)
        model.shown = false
        host.layoutSubtreeIfNeeded()
        #expect(spinners(in: host).isEmpty, "a hidden panel's arc still turns")
        model.shown = true
        let back = try #require(spinners(in: host).first)
        #expect(back.turn != nil, "the shown panel's arc does not turn")
    }

    /// A covered or minimised window, or a hidden app's, stops the arc; it turns again, on the
    /// clock, once the window can be seen.
    @Test func aCoveredWindowStopsTheArc() throws {
        let clock = ArcClock()
        defer { clock.end() }
        let (window, host) = hostInWindow(StatusMark(status: .working, size: size))
        defer { window.close() }
        let spinner = try #require(spinners(in: host).first)
        StatusMarkSpinnerView.windowIsSeen = { _ in false }
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        #expect(spinner.turn == nil, "a covered window's arc turns")
        StatusMarkSpinnerView.windowIsSeen = { _ in true }
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        let turn = try #require(spinner.turn, "the uncovered arc does not turn")
        let seedTime = spinner.layer!.sublayers!.first!.convertTime(turn.beginTime, to: nil)
        let atSeed = try #require(spinner.shownRotation(atMediaTime: seedTime))
        #expect(circularDistance(atSeed, StatusMark.spinnerRotation(at: clock.now)) < 0.5)
    }

    /// A hidden sidebar (⌃⌘S) keeps its views in the window: its arcs stop until it is shown.
    @Test func aHiddenSidebarStopsTheArc() throws {
        let (window, host) = hostInWindow(StatusMark(status: .working, size: size))
        defer { window.close() }
        let spinner = try #require(spinners(in: host).first)
        host.isHidden = true
        #expect(spinner.turn == nil, "a hidden view's arc turns")
        host.isHidden = false
        #expect(spinner.turn != nil, "the shown view's arc does not turn")
    }

    @Observable fileprivate final class PanelModel {
        var shown = true
    }

    fileprivate struct Panel: View {
        let model: PanelModel
        let size: CGFloat
        var body: some View {
            StatusMark(status: .working, size: size).environment(\.statusMarksTurn, model.shown)
        }
    }
}
